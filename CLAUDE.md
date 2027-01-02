# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

KaChat is a native iOS messaging and payment application built on the Kaspa blockchain. It enables encrypted peer-to-peer messaging with on-chain payments using SwiftUI.

**Scope (since 2026-11-20): the all-in-one app again.** The owner reversed the 2026-10-24 split:
KaChat gets back everything KaPay, KaPost and KaPlay do (trading through Trestly (removed 2026-12-07 with kUSDT, back 2026-12-08), .kachat
management, Portfolio, Cold Storage, KaPosts, Public Chats, Chess Online) and what was removed
from KaChat itself (Stats, Kaspa Websites, the widget, Simple Mode, calls), in phases; the other
apps get retired. Port from their current code; the "Removed from the app" list below shrinks as
each phase lands.

**Name: "K" (owner, 2026-11-21).** The app is called K: the home-screen name
(`INFOPLIST_KEY_CFBundleDisplayName`, app and share extension), the permission prompts and every
sentence that means the app say "K", in all 19 languages. "KaChat" stays where it names something
real: the chats tab (`AppTab.chats`) and its list (the wallet tab stays "Wallet": it was "KaPay"
briefly on 2026-11-21 and the owner changed it back; Settings keeps its "Chats" category), .kachat names and profiles ("Edit KaChat Profile",
"KaChat Link"), the Siri
shortcuts, the KaChat-NFC applet, and the chat archive. The
Trestly provider announces itself as "K" with the `KLogo` globe (its rdns stays `com.kachat.wallet`). The project file and main scheme are `K` (`K.xcodeproj`, owner, 2026-11-23; Xcode Cloud's workflow points at them); the targets (and so the `KaChat` module name, which saved data can carry), bundle id and URL schemes are unchanged. The sign-in
screen (`OnboardingView`) shows the K globe (`KLogo`, cut from the app icon) with a teal glow over
"Digital Freedom on the Kaspa Network"; the old `KaChatLogo` and `KaChatAppIcon` images are deleted (2026-11-22).
The bundle name (`CFBundleName`) is "K" too (owner, 2026-11-27): Xcode fills it from the target's name,
KaChat, whatever Info.plist or an `INFOPLIST_KEY_` says, and iOS showed "KaChat" over K's
notifications, so the app target's "Bundle Name K" script phase sets it in the built Info.plist
(its input is that file, so it runs after Xcode writes it and before signing). The app and its
extensions' "Local Build Number" phases take the same input for the same reason: without it they ran
before the Info.plist was written and their number was lost.
The app icon is dark only (owner, 2026-11-22): `AppIcon` has the dark globe (`dark.png`) for every
appearance plus the tinted one; the teal light-mode icon is gone, so don't add one back.

**Light and Dark are both back** (owner, 2026-12-10; K was dark only from 2026-12-03 to 2026-12-10). Settings > Appearance >
Theme: System (the default, follows the phone), Light or Dark (`AppAppearance`, `AppSettings.appearance`). `KaChatApp` applies it
with `.preferredColorScheme` and `WindowAppearance` puts it on every UIKit window; no Info.plist forces a style. The share extension
reads it from the App Group (`shared_app_appearance`). The accent is #0E8C80 in Light (the dark teal is too pale for text on
white) and #70C7BA in Dark. Every new color needs both values: use the system colors, or `KPalette` (ActionSheet.swift:
`cardBase`, `hairline`, `subtleFill`) where code would reach for near-black or faint white. Black text on the accent reads in
both; white text belongs only on a colored fill. The sign-in screen has both too: its dark teal page, or a white with the
same green cast in Light (`OnboardingView.pageBackground`). A Theme picked with a sheet open repaints the sheet too
(`WindowAppearance` sets it on every presented controller, not only the windows).

**No Nextcloud of K's own** (owner, 2026-12-19, 5.6): no connecting a server, no contacts sync, nothing sent through one (photos,
videos, files, long voice notes), no Nextcloud import / export in Contacts or Portfolio, and the camera takes photos only. A
Nextcloud share someone sends (K Android, K Desktop) still previews and plays (`LinkPreviewService`, `NextcloudMediaKind`,
`NextcloudAudioBubble`, the viewer). A login saved by an older build has its app password revoked on its server, then is
forgotten with every `kachat_nextcloud…` setting (`NextcloudRetirement`, at launch; a server that can't be reached is tried on
later launches, forgotten after the fifth). The encrypted chat archive export / import stays (`BackupEnvelope.swift`). Mentions
of Nextcloud below describe what was, except received links.

**5.7 (owner, 2026-12-30), read these over anything older below:**
- **Arcade is Kaspa Hub's page**: its games are Kaspa Hub's own cards (`HubCard`), two across, each with a short `blurb`; the longer text is on the game's screen.
- **Trestly opens straight on which address to connect** (`TrestlyConnectSheet(isSection:)`), no page before it. Cancel and the site's Done go back to Kaspa Hub.
- **Both vaults stay on testnet until Kaspa's quantum hard fork is live on mainnet** (owner, 2026-12-31), and audits leave them out until then. Gifts, invites
  and gift requests are on mainnet, so they're still audited.
- **An Inheritance Vault runs 2 years at most** (`InheritanceID.longestNewMonths`).
- **There is no Welcome Guide** (whatever is said of it below; `WelcomeGuideView` is deleted, its replay in Help & About too): Create New Account
  and Import go straight into K. Language starts as System and currency as USD, both changed in Settings > Appearance. A gift, invite or gift
  request link the account came from pops up as it opens (`KaspaGiftLinkPresenter`), then the backup is asked for; the starter tips wait for
  the next launch (`StarterTips.heldThisLaunch`).
- **Your own picture and banner open full screen** from the Profile tab too (`myPhotoPreview`), and User Info's banner as its picture does.
- **Posts' composer**: Poll, Schedule and Create Thread are on one row, whatever the language (`ChipFit`). A thread's other posts are cards around
  the editor: a tap brings one back into it, in its place (`bringBack`, `editorIndex`), and its x removes it.
- **What lands in Message & Gift Requests rings with K open too** (`postRequestBanner`), not only by push: each gift request, and a new sender's first message
  once, off the push extension's own list (`chat_request_notified_v2`), so the two never both ring. Nothing about a banner depends on the screen that's up.
- **A profile opened from a post is presented by the post's screen** (`profileOver(post:)`), never the feed's: iOS put the post away for it, and closing it
  flashed the feed and slid the post up again. A post opened from there closes alone (`closeThread`), so Back goes one step at a time.
- **A group edit shows mentions as usernames** in the composer, never your own name for a member (only usernames turn back into mentions).
- **A reaction or poll vote that may have gone out gets no Retry** and stays as it is, in every kind of chat. A poll vote is marked on every copy of the poll (`mutatePosts(remoteId:)`) and held while it's sent.
- **A reply composer opens only on a post that's on chain** (`canReply(to:)`), and the reply bar empties only once its reply was taken.
- **A tapped payment opens the app's pop-up, never a half sheet** (owner, 2027-01-01, `tappedPayment`), sent or received. A tip's has View Post (not on Chat Only), View in
  Explorer, Send Message and Copy Transaction ID; before, it opened its post at once. Send Message goes to the key that signed the tip (`tipperAddress`), as a tip can be paid from
  any of the tipper's addresses.
- **The REST API lists a payment some seconds late**, so a read made as K opens can miss one and count as done: K looks once more 20 s on (`readPaymentsOnceMoreSoon`), a tip K was
  told of is read until it's in Your Address (`followReceivedTip`), and a queued payment push that couldn't be read is tried again at once.
- **A portfolio holds what its addresses hold, to the sompi** (owner, 2027-01-01: 4,506 KAS sent to quantum-protected addresses nobody imported stayed in): `PortfolioAddressImporter.parts(of:for:followed:own:)`. Kaspa sent
  anywhere the portfolio doesn't follow has left it; between two it follows it's a plain transfer that counts for nothing, whichever was imported first (`corrections`). Followed means it has that address in that transaction.
  **To or from another address of the same seed phrase it's a Transfer Out / In, never a sell or a buy** (owner, 2027-01-01; `transferOut`, `transferIn`, `seeds`): it changes what's held, and its cost goes with it and comes back with it
  (`CostLots`), so a move is no profit or loss. One transaction can be part sale, part transfer: a row of each. Cold Storage is another seed phrase.
  Never an output's amount (a kUSDT swap spends Trestly's whole pool), and a send several addresses paid is split between them. Each payer has its own fee record, its part of the fee, and fees come out of holdings
  and the value chart (`countedFees`). Importing an address again repairs what older builds recorded.
- A translation that comes back with the same words says Translation unavailable, never "Translated from".
- **A question asked from a bar goes over the window** (`KaPostPanel.shared.ask`): a `.panelQuestion` on Accept / Reject's bar had only the bar's height.

**Rules from the whole-app audit of 2026-12-31 (fixed the same day, AUDIT_2026-12-31.md; built, partly tried in the simulator, not on a phone):**
- **An edit that didn't go out never looks sent** (`OutgoingEdits`, private chats and groups, as public chats): the old words come back, an earlier edit that went out
  included (`restoreEdit`, `restoreGroupEdit`), with Failed and Retry. One cut off by K closing reads Not confirmed (`asRead`), and can be edited again.
- **Posts opens profiles by level** (`ProfileLevel`, `profilesBelow`, `openPosterProfile`, `closeProfile(at:)`): the screen in front presents the next one, however it was reached, and Back goes one step.
- **A post's words are styled in one pass** (`styled(_:spans:isTappable:)`): add a kind of span there, never another walk over the text.
- **Before the phone's first unlock nothing saved can be read** (`FirstUnlock`, WalletManager.swift): K waits for it, then reads the accounts and settings, and never saves a list or settings it couldn't read. The push
  extension rings "New message" then (`canReadShared`). Anything new read at launch and saved back asks it.
- **A read's place is saved with the messages it brought, never before** (`advanceSyncCursor` only marks it; `saveOwedCursors` saves it once the store has them, and not during a sync): move a cursor after its rows are filed.
- Deleting a message, a chat, a group or old messages takes their edits and reactions out of the store too.
- A block time from a server is `UInt64(exactly:)`, and more than a day ahead is no time.
- Discover goes on past address 1,000 while the last ones are used, up to 5,000, and says when it stopped (`stoppedEarly`).
- Inheritance Vaults: a setup's backup isn't taken back while another phone's vault uses it (`hasAnotherVault`).
- Timed Vaults made on testnet before the 2026-12-31 contracts aren't shown any more (`retiredKey`; sends to their addresses stay refused).

**Rules from the whole-app audit of 2027-01-01 (fixed the same day, AUDIT_2027-01-01.md; built and self-tested, not tried by hand):**
- **Something to one person is sealed only for the account signed in**: `refuseIfCannotSeal` right before every build (after any wait), and `QuantumSafeSealing.seal(sender:)` throws for another account. Never nil, which is today's way.
- **Until a restored phone has read a chat, nothing there goes today's way to someone with a published key** (`waitForQuantumSafeHistory`): a text carries a new setup, anything else (a payment's memo too) waits for the chat's key, then is refused, as is all of it when their key couldn't be looked up. A new kind of 1:1 send calls it.
- A chat counts as read for the catch-up only once read to its end (`noteQuantumSafeRead`). Types 3 and 4 are never a message from somebody else (`QuantumSafeReader`).
- **What the Keychain keeps of a group says nothing until the group is on the phone** (`completeJoin`): it outlives a reinstall. An epoch can have two roots: the replaced one is kept and tried (`GroupBag.replacedRoots`, `openMessage`).
- A group's epoch is marked quantum-safe from a box only when the admin sent it.
- **A post is looked up by `lookUpPost`** (`KaPostChainReader.fetchUnlessDeleted` outside the view), never the indexer then the chain: the chain keeps what its author deleted.
- The newest of block times from a server is `newestBlockTime()`, never `.max()`.
- An edit too long for everyone else is refused before the composer is emptied (`MessageEditCodec.fits`).
- **A chat archive restores everything or says it didn't** (`buildChatHistoryArchiveData`, `importChatHistoryArchive`; the owner, 2027-01-01): a store that can't be read or saved is an error, never an empty file or a Done. A group this phone
  is further along with keeps its own keys, name and members and still gets the archive's messages and older keys. Edits, reactions and accepted chats travel too (optional keys). A readable copy always wins over an unreadable one, and what never
  went out (`pending_`) isn't in it.
- **An exported chat archive is quantum-safe** (owner, 2027-01-01): `BackupEnvelope` version 2, its key from the words (`QuantumSafeKeys.archiveKey`; MESSAGING.md, "Encrypted Backup Envelope"). Version 1 is only read, never written again.
  K Android and K Desktop can't open version 2 until they learn it.
- A gift request's sealed note counts once (`seals`): anyone can send a copy of it again.

**Rules from the second whole-app audit of 2026-12-31 (fixed the same day):**
- **A received sound is read in small pieces** (`extractWaveformSamples`, 8,192 frames), and a bubble's own reads go one at a time through `VoiceNoteReading`.
- **A payment REST serves with `is_accepted` false is never filed**: held (`heldWaitingKey`, this account's own under `heldSentKey`), read again while it's fresh, given up after a day. No row turns Failed while one sent is held (`hasSentPaymentWaiting`).
- Rewinding a cursor changes only its saved copy (`changeSavedCursors`); the inbox's is saved with its messages too (`inboxCursorOwed`).
- What the share sheet hands over is added to what's typed in that chat (`addToDraft`), sent by the account it was shared to, and never staged once its row was shown.
- A link's card belongs to one link (`loadedURL`): an edited link starts a new card.
- Words that couldn't be scheduled, or an edit that couldn't be sent, go to Drafts. A failed read is a dash and Try Again, never 0.
- **A profile is written only over one that could be read** (`syncOwnProfile` says whether the indexer answered).
- Chat Only opens what it has no tab for in a sheet (`ChatOnlySheet`: gifts, both vaults). A notification tapped with K closed comes before the account is loaded: wait for `currentWallet` before asking its kind.
- A game board and its arrows are left to right in every language.

**5.6.1 (owner, 2026-12-25), read these over anything older below:**
- **No KaPost wording anywhere people see**: the section is Posts, the button Share as a Post, the search field Search Posts, push and
  banner titles "Posts", errors just "the indexer". Code names stay.
- **A profile link's card** (`KaChatInternalLinkCardView`) shows their picture (looked up for anyone, as in Posts), your name for them or
  @username, and "Profile", never "KaChat Profile".
- **A gift taken back** says "Your gift was returned" (`KaspaGiftManager.refresh`, the extension's `describeGiftReturned`), never opened.
  An invite back in the shared pot says "Your invite was canceled", or "Nobody opened your invite" once its 30 days are up (`describeInviteReturned`):
  a push the extension leaves empty shows the server's own text.
- **Blocks** is Arcade's third game (`BlocksEngine`, `BlocksPlayView`, ARCADE.md §4b): never call it by the trademark, and keep its own
  look (K's accent, a board of 10 by 18). Its rules can't change once scores are on chain.
- **X links** (`LinkPreviewService.fetchXPreview`): X's page says only "X" to anyone not signed in, so a post is read from X's open oEmbed
  (publish.x.com) with X's own picture of it (jf.x.com), shown whole (`imageAspect`); any other X link is named from the link. A card in a
  post is as wide as the post.
- **A Failed message that went out after all goes** (`ChatService.withoutFailedTwins`): the same text Sent to the same person, from the
  Failed one's time to an hour after its last try, whether K was wrongly told it failed or it was typed again. Never a payment, and one
  sent before it settles nothing. A sent message's old `pending_` row leaves the store with it.
- **An unseen panel never holds the place** (`PanelSlot.isSeen`): an error raised under another tab or a pushed screen made every other
  question refuse silently (a chat's trash did nothing).
- **The fee section is one line on a quiet network** (`SendFeeControls`, `NetworkCongestion`): the fee and Advanced, which opens the speeds
  and Edit; busy (the usernames' rule, `FeeEstimate.isBusy`), all of it from the start. A panel opened to pick a fee, and Raise the Fee, pass
  `alwaysFull`. Multisig's Review has the speeds alone (`SendFeeSpeeds`).
- **Links preview whoever sent them** in Posts and public chats: a username isn't needed any more; the allowed list of sites still is.
- **Kaspa another wallet left on these words** (owner, 2026-12-28, `OtherWalletFunds`, `OtherWalletFinder`, OtherWalletViews.swift; KASPIUM_IMPORT_GAP.md):
  Kaspium and wallets like it put change on `m/44'/111111'/0'/1/<i>` and move their receive address on, which K never watches. Import, Discover
  Addresses and Wallet's pull down look along both chains, the older `972` paths and ECDSA until 30 in a row are unused. "Used" is what the REST history
  **or** a node says: the history alone missed coins. Every pull down of Wallet asks about it for as long as it's there, Not Now or not (owner, 2026-12-28, `OtherWalletPresenter`); Manage
  Addresses has it as a card.
  Move to This Account is a `VaultPlan` with its Review, never by itself, to a fresh quantum-protected address. ECDSA is only explained. These
  addresses never become K's own to watch.
- **The Kaspa REST API has an allowance** (2026-12-28; api.kaspa.stream shares it): 3,000 points for a whole internet connection, filling back up at
  about 2 a second, one point an address in a big lookup. Each pull down of Wallet used about 1,450 and left gifts on "Checking…". So a scan asks
  through `AddressActivityService.everUsed(_:owner:)` (used is for good, "never used" for a day, saved per account; what landed since is a node's to
  say, and no node answering is "couldn't check"), never `lastActivity` on every look. A history page waits as long as the server's Retry-After
  says, 90 s at most (`waitsForLimit: false` for a caller with another way to know). A total nobody has checked is "--".
- **A reaction to a message of yours counts as unread** (owner, 2026-12-28, `UnreadReactions`, ChatService+Reactions.swift): in private chats,
  groups and public chats, one per person and message, on the chat's row, the dock and the app icon as a message there does. Taken back, it
  goes; reading the chat clears it. Never one to someone else's message, your own, one you were looking at, or one from before this list began.
- **A fresh address is checked more than once** (`freshAddressUsedState`): K's server, the Explorer's, K's again; for a send to yourself a node
  saying it's empty is then enough (`nodeIsEnough`), so one slow answer is never "Couldn't reach the network".
- **The share site's gift, invite and gift request buttons** go to the store by themselves without K (`openKOrStore`, links/open/open.js): on
  iPhone through the site's other address, so K keeps both `applinks:` domains, and `/gift/open#` never gets anything added to it.
- **Kaspa received with K open is K's own banner, never iOS's** (`ReceivedBanner`, on any address, a chat's payment and a tip too): `willPresent`
  decides as before, then `takesOver` draws it in a small window over sheets and covers; the amount always shows. K's own notices carry their
  full words in `k_received`, and `InAppBanner.userInfoKey`: without it `willPresent` took one with a `tx_id` for its own repeat and showed nothing. Background and closed: iOS's banner as before.
- **A pop-up closes only from one of its options**, never a tap outside (owner, 2026-12-25: `panelQuestion`, `panelNotice`, and a question growing
  from its button, `PanelMenu.Question.mustAnswer`), so each has one that backs out (Cancel, OK, Keep…), last. `PanelGuard` takes
  every touch outside it, Back, the dock and a swipe back too. Menus (the +, a ⋮, a held bubble)
  have no Cancel and still close on a tap outside.
- **The backup is asked for in a pop-up only** (`BackupReminderPresenter`): Back Up Now or Do Later (the six-month check: Check Now), each time K
  is opened, from closed or the background, until it's done. No strip on Profile, no yellow dot, no card on Wallet: they're gone, whatever
  is said of them below. It waits for the guide, sheets and panels; starter tips wait for it. Settings > Account still has Complete Your Backup.
- **Nobody chooses another Chatting Address** when making an account (`ChattingAddressPickerView`, `setChattingAddress` are deleted): import still
  finds the address the words were used at, and an account an older build moved keeps its own.
- **Network Activity** (owner, 2026-12-29), under the Explorer's K Activity: every transaction on Kaspa, each once, block rewards left out. 24 Hours and
  All Time are kaspa.stream's (`/transactions/count/`; Kaspalytics has only full days, from October 2023), 7 Days is Kaspalytics', kaspa.stream's when it
  doesn't answer and on testnet. The card says which.
- **A trait override that isn't set can't be read** (`traitOverrides.layoutDirection`): UIKit raises an exception, so ask `contains` first. With a
  language picked, 5.6 closed at every launch on iOS 17 and later (`WindowAppearance`, 2026-12-29).
- **An `onChange` closure reads the view as it was before the change**: pass the new value on, never read `isHeld` there. A gift left
  unopened in the guide, and a payment request, never came back after it for that.
- **An open 1:1 chat compares what arrives with the list it last saw** (`DerivedMessagesCache.lastSeen`), never with ChatService's: a delete made
  in a tap arrives once memory already has it, and the message stayed on screen.
- **Search in Chats finds the messages themselves** (`MessageSearch`): under the chats that match by name, every message held on
  this phone (private, groups, rooms, bots; the filter applies), newest first, the match marked; a tap opens the chat at it
  (`MessageJumpRoute`, `TakesMessageJump`, older history read in first). The store is encrypted, so the first search of a session decrypts
  every message once off the main thread and later letters look through that; closing search lets go of it. A new kind of message
  content that isn't words must be refused in `SearchableMessage.words`. Requests and blocked chats are never searched.
- **A bio always shows whole** (`ProfileBioText`, User Info too), as on X: no More or Show less (owner, 2026-12-25); its links are
  tappable, through `KaChatLinkRouter.openAnywhere`. A profile link's card says "Tap to view profile", contact or not.
- **Bots are added, not there by default** (owner, 2026-12-25; before, all of them always, never deleted): Chat Actions > Add Bot (`AddBotView`, laid out
  as Add Public Chat; the pill itself with the filter on Bots). `AddedBots` (KaChatBot.swift, per account) says which are in Chats: ones added or opened from a
  link, and any with messages, so nobody lost one they use. A deleted bot goes on sending: its messages are dropped and silent (`addMessageToConversation`, the
  push extension) until it's added back, and then its chat starts empty (`clearDeletionTombstone(startingNow:)`).
- **A profile's buttons are glass** (owner, 2026-12-25: all as Share Profile), yours, other people's and User Info's: `GlassChipLabel`, and
  `CycleCapsuleButton(isGlass:)` for Posts / Replies. Log Out is red on it; Follow stays filled.
- **The fund button opens the Chatting Address's QR code** straight away, no half sheet of choices (owner, 2026-12-25). That screen
  (`ChattingAddressQRView`, everywhere it shows) has What is this?: the address you chat from, about 0.002 KAS a text, 1 KAS to start. Not on
  a wallet-only account.
- **Chats' search bar always shows** (owner, 2026-12-25): no search icon, no Cancel (`PinnedListHeader.showsCancel`; Contacts keeps its own); Chat
  Actions goes while there's text in it.
- **Contacts has Select** (owner, 2026-12-31), on every kind of account: Select All and Delete for several at once (`AddressBookManager.remove(addresses:)`);
  what's picked stays picked while the search changes.
- **Slide a bubble right to reply, as iMessage** (owner, 2026-12-25, `ReplySlide.swift`), in private chats, groups and public chats; the held menu's
  Reply is the same mode. The chat blurs and dims, the message waits sharp over the composer ("Reply"), and the X (in the bell's place), a tap on the
  blur or sending ends it. A row has `.replySlide` last (after `.equatable()`), a list `.replyMode`; something in a bubble with a sideways drag of its own
  has `.keepsReplySlideOff()`. The slide starts only on a bubble, never within 24 pt of the edge; what it decides comes from the recognizer, never from
  the row's `@State`, which is behind the finger on a quick slide.
- **A swipe back is never a tap** (`KaPostsSlideDriverView.isSwiping`, `letGoOfTouch`: whoever holds the touch, asked of the touch itself): the screen moves with the finger, so the quoted
  post under it took the swipe for a tap and opened, and the swipe closed that one instead.

**2026-12-10 (owner), read these over anything older below:**
- **Kaspa Hub is its own page again** (`KaspaHubHomePage`, KaspaHubView.swift): a card per section switched on, in the order
  set in Settings, each `HubSquare` (Wallet's square look: glowing icon, name, `hubBlurb`, faint corner icon); the slider at
  the top right opens Kaspa Hub's settings. A tap on Kaspa Hub from another tab goes to the section you were in (within a
  minute), else the page; on Kaspa Hub in a section, back to the page (`hubTapped`). Closing a section (Kasshi's X) shows the
  page. Kaspa Hub has no hold and no menu any more (`KaspaHubMenu`, `HubMenuState` are deleted); a card held lifts
  with Share (copies its `hub/<slug>` link alone, drawn as the section's card in chats and posts) and Open. This replaces
  "Kaspa Hub is a menu" below.
- **Covenants is a Wallet square** again (`AppTab.insideTabs[.covenants] = .wallet`, `CovenantsHeldText`: what gifts and any
  waiting period hold), in Buy/Sell History's place; Buy/Sell History is the clock at Wallet's top left, there only with a trade in it (owner, 2026-12-25). `Covenants.open` and
  `GiftsRoute` reach it through `InsideTabRoute`.
- **Starter tips** (`StarterTipsPresenter`, ActionSheet.swift): when K opens, Get a Username (an account with no username,
  once a read of its names says so) then Find People to Talk To (no public chat joined), each with Don't Show Again (per
  account), at most once a day, never over a sheet, an open chat or while typing (owner, 2026-12-28: `screenIsFree`, the backup's and other
  wallet's pop-ups too, which wait until it's left), and never in the launch the Welcome Guide ran in (a gift may be waiting:
  `StarterTips.heldThisLaunch`). Debug: `KACHAT_SHOW_TIPS=1`.
- **Usernames for sale** (owner, 2026-12-16) are cheapest first, in the row and on See All, which can turn it round (`PriceOrder`); every page of
  the indexer's is read. Prices and amounts there are grouped (`KaspaUnit.groupedAmount`).
- **Bots share**: a held bot row and the bot's info screen have Share, which copies its profile link alone
  (`KaChatBot.shareURL`); a profile link to a bot draws as the bot's card in chats and posts and opens its chat
  (`KaChatInternalLinkCardView.bot`, `openProfile`).
- **Received notices** read "Received 50 KAS on kaspa:qq…" (the address it landed on), in the bell, K's banner and the push
  (the extension rewrites `address_activity`); a send's leftover going to a fresh quantum-protected address is "Leftover
  Kaspa Moved" (`OwnChangeLedger` notes it in the App Group before the send goes out).
- **Online chess is off** (owner, 2026-12-17: people only play the bots): `ChessOnline.isOn` is the one switch, and its code stays.
  Arcade > Chess's Play opens the bots, its leaderboards and a player's card are the bots' alone, and the arena isn't joined or polled.
  A bot challenge must never wait on `isBusyOnline` (true until the arena loads) while it's off. A 1:1 chat's Play Chess is unchanged.
- **Wallet is one screen** (owner, 2026-12-14): no scrolling, nothing under Transact. The four squares take what the cards above
  leave (`squares(height:)`, the cards measured directly; a preference kept an early reading), Transact's 84 pt kept clear; rows under
  100 pt draw the squares compact (`walletSquareCompact`: name over value, or all on one line when shorter still).
  Short of room for full squares (a banner up), the price card drops its chart line first (`TrendCard.showsLine`). Pull to
  refresh still scans. Claim Testnet Kaspa is in Transact on testnet (`TestnetFaucet`, faucet-tn10.kaspa.stream), not a card;
  off for a day after a claim, saying when it's back.
- **A screen that slides in is complete before it slides** (owner, 2026-12-16, Receive: its address and QR code landed mid-slide and the icons drifted in
  by themselves). Work out what it shows on the screen before (`ReceiveSwitcherSheet.prepare`, `ReceiveQRCache`), and put `.movesAsOne()` before its
  `.transition`.
- Hub blurbs: Usernames "Claim, buy and sell usernames.", Websites "Kaspa based websites." (no ".kachat").

**Three kinds of account (owner, 2026-12-31).** **All Features** (`AccountKind.social`), **Chat Only** (`.chatOnly`) or **Wallet Only**
(`.walletOnly`), in Services/AccountKind.swift (`AccountKind.current`, `isWhole`, `of(_:)`; saved per account in UserDefaults and the Keychain, on this
phone only). Create New Account asks which in a pop-up, All Features always first; Create with a Passphrase (Advanced before) asks the same and
says each is made with a passphrase. Import asks with the same pop-up (no page of its own), so the same words can be any of them, and importing them again changes it.
**So do Settings > Appearance > Account Type's two switches** (owner, 2026-12-31), Chat Only and Wallet Only, on any account, both off being All
Features: a question first, then `WalletManager.changeKind(to:)` signs out and straight back in (drafts kept), so everything starts as the new
kind. Nothing is deleted.
Saved accounts show a tag for the other two (`AccountKindTag`). Something a kind doesn't have: `AppTab.onThisAccount` is nil and
`AccountKind.sayNotHere()` says so. "Posts off" checks ask `AccountKind.isWhole`.

**Chat-only accounts (owner, 2026-12-31).** Every chat (private, groups, public, bots) on one Chatting Address, with Kaspa and Kaspa Gifts to send:
- The dock is Usernames, Contacts, Chats, Settings and Profile (`AppTab.chatOnlyDock`). No notifications screen (owner: "it's all just chats"): no bell on
  Profile, and what would open it opens Chats; pushes and banners come as on any account. Usernames has the red dot of one that expired.
- No Posts, Arcade, Websites, Kasshi, Trestly, Wallet, Portfolio, Cold Storage, Covenants, kUSDT or other addresses. A Kasshi link opens in the phone's browser.
- **One address**: no From step anywhere (`onlySource` in Send Kaspa, a chat's payment opens on the amount), `OwnAddressList` lists the Chatting Address alone,
  nothing is discovered on import, and nothing is said of what its words' other addresses receive (`othersAreQuiet`). The data itself stays readable: they still
  count as its own, and All Features shows them again.
- Profile has, where the posts would be, Chatting Address (its history, Send and Receive), Kaspa Gifts and Your Usernames on Wallet's squares
  (`ChatOnlyProfileCards`; in Settings for an hour before); a gift notification opens the gifts in a sheet (`KaspaGiftsSheet`).
- Someone's @ opens their User Info, never a Posts profile. Texts that name a place it doesn't have are swapped in `WalletOnly.chatWords`.
- Posts its words scheduled with All Features still go out.

**Wallet-only accounts (owner, 2026-12-16).** The sign-in screen lists no accounts: its first button is Saved Accounts
with their number (owner, 2026-12-16), opening them on a screen of their own (`SavedAccountsView`). On a wallet-only account:
- The dock is Usernames, Contacts, Wallet, Notifications and Settings (`AppTab.walletOnlyDock`; `AppTab.notifications` is Profile's bell as a tab); no Profile, Kaspa Hub, chats, posts, rooms, games or websites. A route
  or link to one says so (`AppTab.onThisAccount`, `MainTabView.show`, `KaChatLinkRouter.open`). Settings has what Profile had:
  Log Out, the accounts panel when held.
- **No Chatting Address**: its first address is the **Main Address**, an address like the others. Texts are swapped in one place
  (`WalletOnly.word`, inside `AppLocalization.string`; `accountWord("…")` for `Text`): a new text that says Chatting Address gets its pair there.
- The top bar is everything it holds (`TotalKaspa`, fed by the Wallet tab), never the fund button.
- Nothing social runs: `GroupChatService`, `PublicChatService` and the Posts stores are given no wallet, `addMessageToConversation` files nothing,
  the sync, sweep, inbox scan and contacts' subscription are off, `KaPostsFeature.isEnabled` is false, and push registers no chats and no primary
  address (strangers' messages are pushed to it), the Main Address being among its Received KAS ones. A new social service checks `WalletOnly.isOn`.
- Its words' chats aren't touched: imported again as a social account, they come back. Posts they scheduled still go out.

**Section names (owner, 2026-11-26):** the chats tab is **Chats** (dock, title), KaPost is **Posts**
(Hub tile, title) and KaPlay is **Arcade** (Hub tile, title, the chess invite
text "open Arcade > Chess"), in all 19 languages (`AppTab.label`). This replaces the "KaChat",
"KaPost" and "KaPlay" labels described below wherever people see them (every string since 5.6.1); code names are unchanged.

**Dock and Kaspa Hub (phase 1, 2026-11-20):** the dock is fixed (owner's call, 2026-11-23: no
Customize Dock): Kaspa Hub, Wallet, Chats, Posts, Profile (owner, 2026-12-03: Posts came out of Kaspa Hub, Settings
went behind Profile's gear; `AppTab.defaultDock`, `DockLayout`). The
connection dot is only on the icon of Settings' Connection Status row (owner, 2027-01-01; alone at its top before) and on Profile's gear (`ProfileSettingsButton`, `ConnectionHealth`: green connected, orange connecting, red after 8 s disconnected), on no other
screen. Posts tapped again goes to the top of its feed; from another tab it's as you left it. **Kaspa Hub is a menu** (owner, 2026-11-26): tapping it
on the dock, from any tab or from a Hub section, never shows a Hub screen. A glass panel rises from
the dock's left side, like iMessage's + (`KaspaHubMenu`: about the first three dock icons wide, up
to half the screen tall, every section in a scrollable list with its badge, in the order set in Settings > Appearance > Kaspa Hub (owner, 2026-11-28: hold and drag
to reorder there, saved with Save; its panel is the action buttons' look since 2026-12-02, never the system's glass, `DockLayout.setHubOrder`, `kachat_hub_order_v1`; alphabetical by
the name shown until reordered); a tap outside closes
it). A tap that only opens or closes the menu is caught on the tab bar before the bar sees it, so the dock's glass doesn't move (owner, 2026-11-27; iOS 26's glass swell sits on the window and starts on touch-down, so the window's "FlexInteraction" recognizers are off for a touch it takes, 2026-12-06); any other Hub tap is caught in UIKit's `shouldSelect` / `shouldSelectTab` (`HubTabInterceptor`, MainTabView.swift), so nothing flashes. Held, or pressed and slid up, Kaspa Hub brings up the menu whatever a tap would do, and the
finger slides to a section and lets go (owner, 2026-12-02; the recognizer is `DockHoldRecognizer`, Profile's alone since 2026-12-10). A section picked opens as a Hub section, the normal way: the dock in view with Kaspa Hub lit
(`MainTabView.openHubSection`). The section you last picked is what Kaspa Hub then shows (owner,
2026-11-27, `MainTabView.hubTapped`): from another tab, tapping Kaspa Hub goes straight back to
it as you left it; tapping Kaspa Hub while in it brings up the menu to pick another; with nothing
picked yet (or the menu up) the tap opens (or closes) the menu. It's remembered for a minute
away (owner, 2026-11-27, `HubRouter.rememberFor`): after more than a minute on other tabs, the
section is forgotten (`forgetIfStale`, its kept-alive screens with it) and the first tap on
Kaspa Hub is the menu again, the glass not moving. Closing a section (Kasshi's X) shows Kaspa Hub's page. Hub links and `MainTabView.show` open the section the same way;
Kaspa Hub on KaPost's dock copy opens the menu. There is no Hub grid (removed 2026-11-27 with
`HubPresentation.asMenu`, and its hold sheet's Copy Link with it): `KaspaHubView`
(`Views/Ecosystem/KaspaHubView.swift`) only draws the open section full screen, and the sections
it doesn't keep alive (Kasshi, Websites) only while the Hub tab shows (`HubRouter.hubOnScreen`,
audit 2026-11-27 L17). Signing out resets `HubRouter`. **Choosing the sections** (owner,
2026-11-28): Settings > Appearance > Kaspa Hub (`KaspaHubSettingsView`; nothing changes until its Save, top right, which applies all and closes the screen) switches each section
on or off (`DockLayout.hidden`, `kachat_hub_hidden_sections`, `visibleHub`). The menu and the
Hub's dock badge list only those on; with one on, a Kaspa Hub tap opens it, never the menu; with
none, Kaspa Hub leaves the dock, and anything that opens a
section shows it full screen with a Close button at the bottom (`sectionWithoutHub`, a safe-area strip, so it never covers the section's own toolbar; audit 2026-12-01 L16). **Posts can't be turned off** (owner, 2026-12-03;
it could from 2026-11-28): there is no switch, and anyone who had it off has it back (`DockLayout.hiddenSet` never holds Posts, so
`KaPostsFeature.isEnabled` is true for every social account; a wallet-only account turns it off, so the "Posts off" checks below run there). The top bar's chatting
balance at exactly 0 KAS is a "Tap To Fund Your Chatting Address" button instead
(`FundChattingAddressButton`, owner 2026-11-28), opening its QR code (5.6.1). A section's link is
`https://share.kdigitalfreedom.app/hub/<slug>` (`AppTab.linkSlug`, fixed words: contacts, portfolio,
cold-storage, usernames, kapost, kaplay, websites, explorer, kasshi; also `kachat://hub/<slug>`), which opens
that section for whoever taps it (`KaChatInternalLink.hubSection`, `.openHubSection`). **A public room's link** is a card in posts and their composer too (owner,
2026-12-02, `PublicRoomLinkCard`: Join, or Open once it's in your list); a room's Share this room
copies the room's link alone (owner, 2026-12-06: its preview says "Join #room on K"), no share sheet. A gift, invite, gift request, profile or post link in a post (and its composer) is the card chats draw for it
(owner, 2026-12-09: `KaChatInternalLinkCardView(fillsWidth:)`, `TextParts.kLink`), built in K with nothing fetched; gift, invite
and referral links have their own cards, as arcade challenges do (`KaPostCovenantCard`: `KaPostGiftCard` and `KaPostInviteCard` say who it's from
and Open, or Opened / Expired as the node says, a gift's amount only to the giver; `KaPostGiftAskCard` whose it is and Ask for a Gift). **Kasshi** (owner, 2026-11-26) is its own card (`AppTab.kasshi`, slug `kasshi`), no longer
one of the Websites: kasshi.io in `InAppBrowserScreen` with `powersDown: false` (the node and chats keep running; the X goes back to the tab you came from). It's just the
site: no dock (`.toolbar(.hidden, for: .tabBar)`, owner 2026-11-26). **K signs in to
Kasshi itself** (2026-11-26, KASSHI_INTEGRATION.md): `KaChatSiteWallet` puts the K browser
extension's `window.kachat` provider (same calls, shapes and error codes, plus `platform: "ios"`)
on allowed https origins only (`allowedHosts`: kasshi.io and subdomains; main frame, checked again
at the bridge). Kasshi from Kaspa Hub asks first (owner, 2026-11-27, `InAppBrowserScreen(signInFirst:)`):
"Sign In to Kasshi", which address; then `KaChatSiteWallet.preConnect` connects it, so the site's
`requestAccounts` answers with no sheet and its first `signMessage` within 2 minutes is signed
with no sheet only when it is exactly Kasshi's sign-in challenge for that address (header, address,
a timestamp within 10 minutes, a hex nonce; `isKasshiSignInChallenge`, on kasshi.io and www only,
within the first page loads; audit 2026-11-27 M2); later signs and every send still ask. A send
whose outcome is unknown answers 4002 with its txid and holds the page's sends for 10 minutes
(`maybeSent`, M3). Cancel browses signed out; a failed sign-in says so (`signInError`). The
browser's "closed" state is cleared whenever it shows (`reopen`) and set only when the web view is
torn down: closing on onDisappear made a Kasshi brought back answer "K closed this page."
Otherwise `requestAccounts` opens Connect (`SiteWalletSheets.swift`), where the person picks
the Chatting Address or another regular address (`OwnAddressList`, never quantum; the pick is
remembered per account and site, `kachat_site_connections_<wallet>`); `signMessage` opens Sign
(KasWare's personal-message Schnorr, hex, with that address's key); `sendKaspa` opens
`WithdrawKaspaView` on its Review (`siteHost`, `onSent`: address, amount and From fixed). One
sheet at a time, 3 s after a decline; a sheet closed without an answer is a 4001. Chats draw it as
their internal link card with the card's own icon, KaPost as `KaspaHubLinkCard` (posts and the
composer). The site serves `/hub/<slug>` and lists `/hub/*` for the app (KACHAT_APP_LINKS.md). A section opened from the Hub stays alive, hidden, when you leave it
(audit 2026-11-21 #28): KaPost, KaPlay, .kachat, the Explorer, Covenants and Cold Storage come back exactly
as left (Chats, Wallet, Contacts, Settings and Websites still close). Hidden sections pause their
polling through the `hubSectionHidden` environment value and `onScreenPresence(appear:disappear:)`,
which counts a hidden section as gone; use it, not onAppear/onDisappear, for any new timer or poll in
a Hub section. A tab's screen is the same in either place (`AppTabContent`);
routes open a tab wherever it lives (`MainTabView.show`), and the Hub's dock badge adds up the
tabs inside it. A new feature is a new `AppTab` case; it lands in the Hub. Chats shows the unread count of its chats and groups on the dock, Wallet a red dot
while one of your usernames has expired and is in grace (`AppTabBadge`, owner 2026-11-27; see
"Expired usernames"). Group chats
share the chat list with 1:1 chats, by latest activity (`ChatListView`, since 2026-11-04; group
notification taps land there). A row's preview shows its last message's newest edit (1:1 from
`ChatService.previewEditsByTxId`, read for every chat's last message as the list loads; groups and
rooms from their edit indexes; 2026-11-25). **Everything is one list** (owner,
2026-12-02, ending a few days of separate pages): chats, groups, public chats and bots by latest activity, and
the "Chats" title is its filter (`ListFilter`: All, Private Chats, Group Chats (owner, 2026-12-03; groups were under Private Chats before, and the + is New Group Chat there), Public Chats, Bots; `TitlePicker`, shared with
Posts: the action button's own panel under the title, never the system's glass menu, drawn by `PanelMenuOverlay`; tap, or hold and slide, a tab beside it naming what's shown). The search field is always
there (5.6.1); the top left icon opens Contacts (`showContacts`: pushed; a chat asked for from it waits for it to close). **Bots** are rows once added (5.6.1's rules; the last message, or what the bot does), and can be
pinned, silenced, marked and deleted, never renamed (owner, 2026-12-04: `BotNames` in MessageNotification.swift, read by the app and the
notification extension before any contact, Address Book or username; a new bot's name goes there and in the extension's strings too). Your own chat (Your Address) is always the first row (owner, 2026-12-04), except in search results. **Pins** are circles above the list in a grid, 4 across and 2 down, at
most 8 of any kind (`PinnedGrid`, `resolvedPins`, `maxPins`; a ninth is refused with a toast, and one saved past 8
by an older build stays in the list); the filter applies to them too, and a held circle lifts with its menu, like an app on the Home Screen (below).
Select (`selectionButtons`) marks read / unread, silences, pins and deletes any mix, the pinned circles too (a tap picks one there; owner, 2026-12-03), leaving out of Delete
your own chat. Opening something the filter hides (a notification) puts the filter back on All, as does Chats
tapped again on the dock. Pins are saved as "c:<address>" and "b:<address>" in `kachat_chat_circle_pins_<wallet>`,
groups in `kachat_group_pins_<wallet>`, public chats in `kachat_room_pins_<wallet>` (pinned groups and rooms show at once on
launch from a sealed copy of what was last shown, `ChatListSnapshotStore.Pins`, until their stores open); while searching, pinned ones show in the results instead. Settings > Chats & Posts > Who Can Message You?
(`WhoCanMessage`, 2026-11-23): Anyone, or Only Users with a Username, which hides 1:1 Message
Requests from senders with no .kachat name (`isHiddenRequest`; not deleted) and keeps the push
extension silent for them (`chat_who_can_message` in the App Group, checked against
`shared_identity_names`). The extension files the senders it silenced for want of a known name
(`chat_hidden_request_addresses`); once the app knows their name the request rings once from the
app (`ChatService.announceNamedHiddenRequests`, audit 2026-11-24 #13). Accepted chats and group
invites aren't affected. Accept on a request opened from Message Requests closes the sheet and opens the chat in Chats
(owner, 2026-12-05: `requestAccepted`). Being added to a group
is only a request: it waits in Message Requests (`GroupChatService.groupInvites`, its keys in the
Keychain) and you aren't in the group until you accept. Your answer goes on chain, encrypted, so
your other devices, a restore of your words and the group all know (MESSAGING.md, "Group invites");
member rows show Invited or Declined. Creating a group and adding members confirm in a half sheet, then show
every transaction in a progress half sheet (`GroupActionSheets.swift`, fed by `GroupChatService`'s
`GroupActionReport`: setting up, each invite or "Sending the new group key: 3 of 10", the recovery
copy, the photo), which can't be swiped away until Done (owner, 2026-11-24). Chats'
floating + raises New Chat, New Group Chat and Add Public Chat (`FloatingActionMenu`). Wallet (`WalletView`, since 2026-11-04; its Receive first asks Kaspa, kUSDT or Kaspa Gift,
owner 2026-12-12)
holds the account's money, laid out as KaPay's Wallet tab (2026-11-19): Kaspa's price chart (owner, 2026-12-02, `WalletPriceCard`,
opening the full chart, where the USD beside the price opens a panel of what to compare against: bitcoin, VOO, gold, silver (owner, 2026-12-04; a gear and a sheet before); it left Portfolio, whose Value card is now the whole width, both `TrendCard`),
one Assets row (`WalletAssetsRow`: the Kaspa and kUSDT logos and what everything is worth; a Kaspa-only row from 2026-12-07 until
kUSDT came back on 2026-12-08), opening Assets (`WalletAssetsView`: a row each with its total; Kaspa opens
Manage Addresses, kUSDT Manage kUSDT; the rows were on Wallet itself before), and (the Chatting Address card is gone since 2026-11-28: Receive offers it), Your Usernames
(`YourDomainsCard`, labeled Your Usernames since 2026-11-23: the account's .kachat names, opening
`KachatLiveDomainsTab`, whose empty state says No usernames yet and Claim a Username) and Buy/Sell
History cards, with Portfolio and Cold Storage (`ColdStorageListView` on Wallet's stack) first, as squares, two across (owner, 2026-12-07; three across with Covenants from 2026-12-03), `WalletSquare`: K's green wash and edge, the icon in a glowing circle, the value big over the name, the icon faint in the corner, sinking when pressed (`WalletSquarePressStyle`) (owner, 2026-12-02: `PortfolioView(embedded:)` pushed on Wallet's stack, what
every portfolio is worth beside it). Neither is a Kaspa Hub section any more, nor is Contacts, which opens from Chats' top left (`AppTab.insideTabs`,
`AppTab.home`); their `hub/…` links open them there (`InsideTabRoute`).
Send, Receive, Request Payment, Swap and Buy (see "Swap") rise out of Transact, a wide pill at the bottom center (owner, 2026-12-02: `actionsMenu`, a
`FloatingActionMenu` with `pillTitle`; a row of four round buttons before). The eye at Wallet's top right hides every amount on that screen but Kaspa's price
(owner, 2026-12-09, `WalletPrivacy`: the top bar's balance, Assets' worth, Portfolio's value; kept across launches). Both chart screens (KAS Price, Value Over Time) swipe back; only a
touch starting on the chart itself holds iOS 26's full-width swipe off (`ChartTouchOverlay`).
Pulling Wallet down always scans every address for balances (2026-11-20, `scanAndRefresh`): Kaspa's
`discoverSpendingAddresses` and kUSDT's `discoverHoldings` side by side, then the balances. Profile
(since 2026-11-21) is your KaPosts profile (`KaPostsView(rootMode: .myProfile)`): banner, avatar,
name, follows and bio, then your posts and replies; under the header Edit Profile, Share Profile
(`ShareProfileSheet`: K's QR screen, `AddressReceiveView`, with your picture and username, and Copy Share Link) and Log Out. Help moved to
Settings. The old `ProfileView` screen is no longer a tab. **Every notification is behind Profile's
bell** (top left since 2026-12-03, Settings' gear at the top right, `AllNotificationsBell` → `AllNotificationsView`, since 2026-11-21): one list,
newest first, of KaPosts activity, the wallet's (Kaspa and kUSDT received: always listed, with
notifications or Address Activity off too, those app-wide switches only deciding the ping, owner
2026-11-27; but an address whose own notifications are off, or a Cold Storage account with Alerts
Off, stays out of the bell entirely, owner 2026-12-01, `AddressActivityNotifier.listsInBell`),
your usernames' events
(renewal open, expired, freed, offers, sales: source `.kachat`, a tap opens the name; since
2026-11-27, before which the bell refused them) and every @mention
of you in a public chat or group (owner, 2026-11-25: `GlobalNotificationCenter.recordMention`,
source `.mention`, whatever the room's bell or the group's setting; a row opens the room at the
message, `PublicChatJumpRoute`, or the group; a room's backfill adds only mentions since you joined
it and under a week old, a room you haven't joined gets its row from the push
(`recordMentionPush`), a message deleted for everyone takes its row and notification with it, and
the bell keeps its 100 newest by time; audit 2026-11-27 M8, L10, L13) (`AllNotificationsView`), in a sheet with Done: no tabs, no settings gear, no
back arrow (owner's calls). Clear All sits top left (asks first) and a row swipes left to Delete
(owner, 2026-11-28). Both stay gone on this phone: wallet, username and mention rows by id
(`GlobalNotificationCenter.remove` / `clearAll`, `globalNotifCenter.removed.<wallet>`, refused by
`record`); KaPost rows, which the indexer serves again on every load, by id and by a "cleared
through" time (`KaPostsNotificationCenter.dismiss` / `clearAll(through:)`, `isRemoved`), and the
list stops paging once it reaches what Clear All hid. A "followed you" row opens that person's User Info over the bell
itself (`followerInfo`, owner 2026-12-02: nothing closes first; closing it is back to the list, and Open Chat / See All Posts close both, `closeHost`), never the Posts feed. The dock badge on Profile adds both unseen counts up; Settings > Appearance > Show Profile Badge turns its number off (owner, 2026-11-28, `AppTabBadge.profileBadgeShown`; the bell and the app icon still count). Profile has no
floating button and no See All Posts (owner, 2026-12-03: Posts is on the dock). Neither the Wallet tab nor the KaPosts menu
lists notifications any more; a push naming no post opens the bell (`NotificationsRoute`). Posts
and Replies on a profile change only with the cycle button, fading as KaPost's feeds do (owner,
2026-11-24: no sideways swipe). KaPost's three feeds
(Following, Feed, Popular) are picked by tapping the Posts title (`feedPickerTitle`, `TitlePicker`,
owner 2026-12-02; a cycle button before), with a tab beside it naming the one you're in, fading between them; no sideways swipe. **Posts has no menu** (owner,
2026-12-02; the hamburger's card, `KaPostsFeedDrawer`, is deleted): Search is top right, and the
floating button at the bottom right is an action button: New Post, Bookmarks, Drafts and Scheduled,
each opening its own screen (`savedScreen`, `SavedPage`). **The action button** is shared (`FloatingActionMenu`,
owner 2026-12-02): tap it and a glass panel of choices rises out of it, or hold it, slide to a choice and let go.
Chats' + (New Chat, New Group Chat, Add Public Chat) and Portfolio's + (add, import, export; no sheet any more) and
Wallet's (Send, Receive, Request Payment, Swap, Buy) and Contacts' (add, import, export) are it too; use it for any new floating button with more than one choice. Chats', Contacts', Portfolio's, Posts' and Manage Addresses'
are named pills at the bottom center as Wallet's Transact is (owner, 2026-12-17: `pillTitle` Chat Actions, Contact Actions, Portfolio Actions,
Post Actions, Address Actions; Chats' says New Group Chat or Add Public Chat with that filter on), and Manage Addresses' Address Visibility is in its pill, not at
the top right. A list under one keeps about 80 pt clear at its bottom. Muted and Blocked are in Settings > Chats & Posts (`KaPostsModerationList`). Scrolled down, a feed shows
a back-to-top button above the compose button (owner, 2026-11-27, `backToTopButton`, as a chat's
jump to the newest message): it jumps to the top, again if the lazy feed landed short. "View thread" (as on X, owner 2026-11-25) shows
only under a post whose poster replied to it themselves, and the Thread section holds only that
poster's chain of posts (`loadSelfThreadChain`); anyone else's reply, even the only one, is a
comment, listed below. The probe's saved answers moved to `_v2` keys, so posts wrongly
marked before are asked again. **Scheduled posts can be edited** until 2 minutes before
their time (owner, 2026-12-01: tap one on the Scheduled screen, or swipe right; a pencil marks
them, redrawn each minute): the composer as Edit Scheduled Post (`editingScheduled`), text and
time, no poll or thread, the time can't be cleared. Save signs the new version on exactly the
original's coins (`buildScheduledPost(reusing:avoidingIds:)`, `buildPayloadSelfSendTxSpendingAll`,
which refuses over the input cap or standard mass), bumping the fee a sompi at a time until its
id was never used by any version of that post (`previousIds`: signatures are deterministic and
the indexer keys posts by id), so the two can never both go out. While it saves the row is busy
(`KaPostsScheduledStore.editing`: no tap, swipe, submit or cancel). Then `cancelForEdit`
re-reads the entry and the margin; a NOT_FOUND for a post the indexer held is checked against the
node (mempool, then the original's coins) and reported as already gone out; then the new version
is scheduled (its text goes to the owning account's Drafts if that fails, and "sends from this
phone" is said when the indexer didn't take it). **Posts off cancels and deletes every scheduled
post** (owner, 2026-12-01, `purgeForPostsOff`): owed cancels are the only Posts indexer calls
made while Posts is off, retried on every activation. **Conversations look like X** (owner, 2026-11-25): the post you
open is drawn as X's focused post (`KaPostCellView.focusedLayout`: avatar and name on one line,
text full width and larger, "12:00 PM · Nov 25, 2026", the actions between two rules); the
poster's own continuation follows joined by the avatar-column line, no "Thread" header; then
everyone else's replies with no heading (nothing when there are none), ordered poster's first,
then yours, then people you follow, then the rest, most liked first within each
(`commentsExcludingThread`). A reply shown outside its conversation (a profile's Replies,
Bookmarks) says "Replying to <name>" (`replyingToLabel`, from the reply's first signed mention,
which K writes as the parent's author). Feed rows keep the full date under the actions. A plain repost is a quote with no words, so a repost of a repost shows the post that was reposted, not the middle reposter's empty card (owner, 2026-11-27: `KaPostQuotedEmbed`, `KaPostRepostOrigins` follows up to 5 reposts by `get-post`, else the chain; the quote composer does the same). **A repost is drawn as X draws
one** (owner, 2026-12-09, `presentingReposts`): the row is the post reposted (its author, words, counts and time; every action, the
tap and Repost act on it), with "Alice reposted" / "You reposted" above (`DraftPost.repostedBy`, `KaPostCellView.repostLine`; a tap
opens the reposter). Its full copy is the list's own, else fetched once (`repostOriginals`, `fetchRepostOriginals`, kept current by
`mutatePosts`), else built from the quote until then. Each post shows once per list, where it last appeared: the post itself
further down and anyone's other repost of it go. Feeds (after Following's filter, on who reposted) and profiles' Posts; a quote
with words stays a quote card. Repost on a repost of a repost reposts the post (`repostSubject`).
Tapping your own @ anywhere (rooms, KaPost posts, a member's View Profile) opens the dock's
Profile tab, never a visitor's copy in Kaspa Hub (`KaPostsDeepLink.openProfile`, owner
2026-11-25). The dock copy over KaPost's full-screen screens has a fade under it
(`KaPostsDockFade`), so text doesn't run through its icons, and is spaced as the real dock is
(`DockCopyItemsLayout`: Kaspa Hub's wider slot, medium labels; 2026-11-26). A public room hidden behind another
tab keeps its rows for 2 minutes (`windowTrimWork`) and its scroll place: only a reader who was at
the newest message is taken to the newest on return.
Tapping the dock over KaPost's full-screen screens closes them through UIKit with no animation
(`closeAllCovers`), so the tab shows as from any other tab, never a slide down. Switching
accounts shows the loading globe between the Log Out and the sign-in
(`WalletManager.isSwitchingAccount`), never the sign-in screen. On someone else's profile
Follow, Chat and Tip (owner, 2026-12-01: the tip sheet, as Tip In sets) sit under the follow counts, and
the top-right QR button opens their Chatting Address (tap anywhere to copy) with View in Explorer. Their avatar and banner open full screen when tapped
(`KNSAvatarFullscreenView`, `KNSBannerFullscreenView`).
**User Info** (`ChatInfoView`, owner 2026-11-26) opens with Profile's header: banner, avatar,
See All Posts (their KaPost profile, posts and replies, also when Posts wasn't running: `presentPendingProfile`; yours opens the Profile tab), the name
(still typed in place with the pencil and kept by Save, with or without a contact; Save shows only once it changed, owner 2026-12-02), Following and
Followers (tap for the lists, `KaPostsFollowListView`; follows go through
`KaPostsView.toggleFollow`), the bio, then Add as Contact (Edit Contact once saved) and Share.
The old Add to Contacts row and the big Share Profile button are gone. The address is three rows
(owner, 2026-12-02, `addressRows`; a bot's screen has only these): Copy Address (copies at once),
Show QR (`AddressReceiveView`, as their Posts profile's QR) and View in Explorer. A public room's avatar > View Profile
opens User Info over the room too (owner, 2026-12-01; your own avatar still opens Profile), with no
contact saved until something on it is: Save writes only a changed name or notification setting
(`ChatInfoView.saveChanges`), and a refused add (one of your own accounts) says so. The push
extension treats a contact that isn't accepted (`SharedContact.accepted`: not auto-added, or
written to, or accepted in Message Requests) like an unknown sender, so viewing a profile never
lets a stranger's first DM past Who Can Message (audit 2026-12-01 M6).
**Rules from the 2026-11-21 audit (fixed 2026-11-22, AUDIT_2026-11-21.md):**
- Public rooms: the block stream only covers rooms with no working indexer and the room open on
  Wi-Fi; other bell-on rooms come from the sweep (on the foreground beat) and push. With no such room the block handler
  is removed. The Chats list watches `PublicChatRoomSummaries` (publishes only on a real change), not
  the service. Room reply quotes come from the stored original (`replyToId`), never the envelope.
- Trestly: a trade whose `execute` gives no answer is "maybe sent": its coins are reserved and the
  address refuses new trades for 10 minutes or until the earlier trade shows on chain.
- The in-app browser (Websites, explorer, faucet) keeps to its starting site, sends other sites to
  Safari, shows the live host, and uses a non-persistent data store.
- Every in-app website (`InAppBrowserScreen`, Trestly, Buy Kaspa) has a refresh button at the top
  right (owner, 2026-11-26: `WebPageRefreshButton`, `WebPageReloader`); it shows a spinner while the
  page loads and still reloads a page stuck loading.
- Their web views ignore the keyboard's safe area (`.ignoresSafeArea(.keyboard)`): WebKit moves the
  page for the keyboard itself. SwiftUI resizing it too made Trestly's page jump on every tap in
  Stripe's fields, so Paste, AutoFill and texted codes failed (2026-11-26).
- `.kachat` social avatars are looked up only for you, your contacts and chats, profiles you
  opened, and the person a send goes to (its Review's To row, `SendReviewParty`, owner 2026-12-01: picture or the default avatar, username when there is one) (`KachatSocialImageResolver.mayLookUp`), except inside Posts, where any author's may be
  (owner, 2026-11-30, as K Android build 13: `\.avatarLooksUpAnyone`, set on KaPostsView, the
  follow lists and the Posts notifications; platforms see the viewer's IP, accepted). Outside
  Posts a saved answer still shows; only new lookups are gated. Identity lookups are batched
  (`/identity/batch`). In 5.5 (5.4 is on the App Store).
- Delete Account removes every ported store (`WalletManager.removeLocalData`); Log Out keeps the
  `.kachat` reminders (`kachat-reminder-` ids). The Profile bell reloads per account.
- The chat you're reading never pings: `activeConversationAddress` / `activeGroupId` say which is open, and only the
  screen that opened it closes it (`viewer`, 2026-12-03: an older chat screen closing after a new one had opened
  cleared the new one's mark, so its messages pinged and counted as unread).
- Banners while the app is open (owner, 2026-11-22): the app banners new 1:1, group and room
  messages itself (`InAppBanner` in KaChatApp.swift) and new KaPost activity on your posts (the
  `KaPostsNotificationService` poll, `KaPostsBannerLedger`), one banner per message or action:
  skipped when its push is already showing, and a later push is listed without a banner
  (`willPresent`). In the background and when closed, pushes alone. Never a second banner for
  a push that already came (owner, 2026-11-22): the notification extension records every push
  in the App Group (`recordPushArrival`, `push_arrivals_v1`: txid, request id, `kaposts:` key,
  30 min), and every app banner (chats, groups, rooms, KaPost, Received KAS) first checks
  `InAppBanner.pushArrived`. That covers the push you tapped to open K, which has left
  Notification Center.
- **A message's notification shows who sent it** (owner, 2026-12-03, as Discord): their picture, K's icon small in its corner; K's person glyph for someone without
  one, a bot's symbol. 1:1 messages and payments, groups and public chats (there the sender's name is the title, the place under it), pushes and
  K's own banners alike. Nothing else (Posts, wallet, usernames, Message Requests). `MessageNotification.dressed` (Utilities, also in the notification extension)
  builds it from an `INSendMessageIntent`, never donated. It needs the Communication Notifications capability on the App ID and `NSUserActivityTypes` in Info.plist.
  The extension can't look anyone up: `SenderPictureSync` (KNSAvatarView.swift) keeps small copies in the App Group, a folder per account (`SenderPictures`), from
  what the phone already holds. Read a room's or group's sender with `MessageNotification.senderName(of:)`, not `subtitle`. Room pushes other than mentions
  carry no `sender` until the indexer sends it (INDEXER_HANDOFF.md 2026-12-03), so they keep K's icon; `simctl push` doesn't run the extension.
- Only something that just happened rings (owner, 2026-11-25): every banner K posts itself checks
  the age of what it announces. Chats, groups, rooms and dollar notices: 3 minutes
  (`InAppBanner.isRecent`); KaPost: 10 minutes; Received KAS from the catch-up: 3 minutes by
  block time; Received kUSDT: 6 minutes by the coin's block time (`TokenWallet.ringWindow`). Anything
  older (found on opening K or switching accounts) goes to the bell only, dated when it happened;
  "Balance increased" (the catch-up couldn't find the transaction) is always bell only.
- **One foreground beat** (audit 2026-11-25, `ForegroundBeat` in NodePool/ForegroundBeat.swift):
  the room sweep, KaPost's poll (each beat without push; every 5 minutes with push), the kUSDT
  poll and the group pass (no group open) sleep to the
  same wall-clock beat, 30 s on Wi-Fi and 60 s on cellular, a second or two apart, so the radio
  wakes once per beat instead of about ten times. A new foreground poll uses it, not its own
  interval. The open chat (2 s while busy, else 8 s; see Live Message Delivery), open room (8 s) and open group keep their own cadence, as does
  Buy/Sell's deposit screen (10 s, only while it shows: someone is watching for their payment).
- **Audio** (audit 2026-11-25): no category at launch. Every voice player and recorder (1:1,
  groups, rooms) goes through `VoicePlaybackCoordinator`, which sets the category right before
  and deactivates with `.notifyOthersOnDeactivation` after, so music resumes. Voice bubbles cache
  their duration and waveform (`VoiceNoteInfoCache`) and decode off the main thread.
- KaPost pushes (owner, 2026-11-22): the extension titles them "Posts" (the server sends
  "KaPosts") and names the actor from `actor_pubkey` as K does: a contact's name, else their
  .kachat name from `shared_identity_names` (the registry's cached names, newest 500, written
  with the contacts sync; nothing looked up), else the server's subtitle.
- **A tip is never a chat with the other person** (owner, 2026-12-14, replacing what follows): received or sent, it's
  filed in Your Address (your own chat), quiet, its card saying "From @name" / "To @name" (the row's last line, "From: <address>"
  / "To: <address>", read by `paymentCardParts` as `counterparty`); the received one is announced by Profile's bell and a
  Posts notice ("Posts", "Received a tip", opening the post). `addMessageToConversation` redirects any payment
  `KaPostTipLedger` knows (`tipRowForOwnChat`; `noteTipReceived` files tips from payloads); a sent tip moves there once it
  has gone (`moveSentTipToOwnChat`), dropping the chat with the poster if it was empty and auto-added. The extension words a
  tip's payment push as a Posts notice (`applyTipAsPostsNotice`) and leaves the KaPost push a KaPost notice; the Posts poll
  banners tips.
- KaPost tips in chats (owner, 2026-11-22): a tip (`kchat:1:tip:`) is a payment in the tipper's
  1:1 chat. `KaPostTipLedger` (App Group `kapost_tips_v1`: tip txid -> post txid) is filled when
  K sends a tip, by the notification extension, or by reading the payment's transaction once;
  the card then says "Received tip" / "Sent tip" (`PaymentCardHeading`) and a tap opens the
  payment's pop-up with View Post (2027-01-01; the tipped post itself before). One notice per tip, opening the chat: the indexer
  sends a payment push and a KaPost "tipped your post" push with the same collapse id (the tip's
  txid); the extension words both "Received a tip: X KAS" in the tipper's chat thread (the KaPost
  one rewritten as a `payment` push) and makes whichever comes second quiet (`pushSeenBefore`).
  In the app, the chat banner says the same and the KaPost poll posts no tip banner.
- Dollars in a chat (owner, 2026-11-22): a contact's Send Dollars pings under their name like a
  Kaspa payment: the push reads "Sent you kUSDT" (no amount: only the sender's claim), the app's
  banner "Sent you 1.00 kUSDT" once the coin checks out (`postTokenPaymentBanner`, keyed by the
  notice message's txid like its push). The wallet's own "Received kUSDT" skips any coin a chat
  notice filed, and holds a new coin on the Chatting Address up to 2 minutes
  (`TokenWallet.noticeWait`) waiting for that notice, so there's one ping, not two.
- A payment notice that couldn't go out (`keepUnsentNotice`: usually the payment's own change
  isn't spendable yet) is retried every 20 s while open, for 15 minutes
  (`scheduleUnsentNoticeRetry`), not only when the chatting balance changes: a balance-only retry
  held Android's kUSDT notice until an unrelated 10 KAS payment arrived (2026-11-22).
- Cold Storage never shows a kpub as text (owner, 2026-11-22): not on the account list, not on
  the account screen, not under the kpub QR. The kpub QR (`ColdStorageKpubQRView`, "Watch This
  Account") is laid out as every receive screen (`AddressReceiveView`, owner 2026-11-27). It is copied from the account's card on the list (Copy kpub). Fiat amounts are grouped ("$1,234.56", `formatFiatAmount`).
- **The Cold Storage list** (with no account yet, a What is KasSigner? button opens its video; owner, 2026-11-27, `ColdStorageListView.accountCard`) shows each
  account on Manage Addresses' card look (`BalanceCardBackground`):
  - Its name and balance (its addresses summed: `lastKnownBalance` at once, then
    `getAddressList`), worth in your currency.
  - Copy kpub, kpub QR, Rename (in place, `ColdStorageAccountCard`; an empty name keeps the old
    one) and Alerts On / Off (receive notifications) right on the card (`AddressCardActionButton`,
    shared with `ManagedAddressCard`).
  - A red trash at the card's top right: "Remove Cold Storage Account?" first (owner, 2026-11-27); the question and Remove are
    in the app's panel beside it, multisig's too, owner 2026-12-03: `PanelMenuDots(look: .trash, question:)`; a hold does nothing there).
  - Tap to View Addresses. There is no ⋮ on the list, and none inside the account.
- **The Cold Storage account screen is laid out as Manage Addresses** (owner, 2026-11-27,
  `ColdStorageDetailView`):
  - The full-width Total Balance card, then each address on `ManagedAddressCard`, sorted as
    Manage Addresses sorts: unused first, newest first, then used.
  - Each card has the quantum tag, Used / Unused, Copy, Send, Receive and Rename, and Tap to View
    History. A regular address's top right is a Hide button (eye with a slash,
    on `ManagedAddressCard`) that hides it at once; there's no Send to Chatting Address
    in Cold Storage (owner, 2026-11-27). A quantum address keeps the ⋮ for Hide, Edit Address
    Number and Stop Watching.
  - Swipe left to hide. An address holding Kaspa never hides.
  - Top right: Address Visibility only. The account's own actions (kpub, rename, alerts, remove)
    are on its card on the list (owner, 2026-11-27).
  - The floating + asks Regular Address or Quantum-Protected Address (scanned from the unit), in the action button's panel: the camera opens at once, a wrong code says why over it, then its name; its number on the unit is in the card's ⋮, owner 2026-12-03 (`QRScannerView(isStep:refusal:)`).
  - Pulling down runs Discover Addresses, with the count under the Total Balance.
  - An address's page shows the full address on its card and has no Send / Receive bar.
- **KasSigner multisig** (owner, 2026-12-03, mainnet only): a Cold Storage wallet that spends only with M of its N KasSigners
  (2 to 5 keys), on Kaspa's 45' scheme as rusty-kaspa's wallet and KasSigner v1.1 make it. K holds public keys only.
  - `MultisigGroup` (keys in cosigner order, the `multi_hd45(M,kpub,...)` descriptor, redeem scripts, addresses; `MultisigImport` reads
    what a unit shows), `MultisigTransaction` (a spend as a KSPT 0x06 with its signatures so far), `MultisigManager` (the wallets and the
    spends waiting, per account: `kachat_multisig_*_<address>`), `Views/ColdStorage/MultisigViews.swift`. `KsptCodec.encodeGroup` writes it;
    frames are v1.1's (`QrFrameChunker.V11.display`).
  - **Check any change to these with `MultisigSelfTest`** (debug builds, its comment says how): KasSigner's own vectors, byte for byte,
    from the addresses to the finished transaction, and altered replies refused.
  - A request or reply is trusted for nothing: every input's script and every output marked as change are rebuilt from the group's own keys,
    every signature is verified over the transaction, and a reply for another transaction is refused. Before sending, every coin must still
    be there. What the screens show comes from the transaction, never from what was typed.
  - **The wrong kpub makes a wallet nobody can spend**: the unit's watch-only (44') and multisig (45') kpubs look the same. A bare one is asked
    about ("Is This the Multisig Key?"), one K already watches as an account is refused, and creating or importing ends on checking the first
    address on every unit. Keep all three.
  - Each cosigner receives on their own branch (the key set as Yours); K watches every branch, receive and change, 20 past the last used, and
    sends change to a fresh address of its own branch. Cosigners are numbered from 0, as on the unit.
  - Signing: one KasSigner after another scans the code, and K reads each reply; the next code carries the signatures so far. A spend waits in the
    wallet until it's sent or deleted; one a cosigner has sent reads Already sent (`MultisigManager.gone`), never deleted by itself. Its strings are English until the owner settles the design.
  - **Its screen is a Cold Storage account's** (owner, 2026-12-03, `MultisigWalletView`): Total Balance, then each address on `ManagedAddressCard` with
    Copy, Send (from that address alone), Receive, Rename, Hide and history (`ColdStorageAddressTransactionHistoryView(multisigWallet:)`), and Address Visibility.
    The + adds the next receive address (never more than 20 unused in a row: no signer's K looks further) and has Paste / Scan Transaction and Send from All
    Addresses. Change and other signers' addresses show while they hold Kaspa. Names and hiding are by `MultisigPlace.key`. No quantum tag: every signer has the keys in the descriptor.
  - **One KasSigner holding several seeds works** (owner, 2026-12-03): it signs with the seed in use, so you sign, pick the next seed and scan again.
    The wallet is made on the unit (Create Multisig, Use Loaded Seed for each key) and K scans its descriptor. `MultisigWallet.isAllMine` (Keys: All the Keys Are Mine) hides everything about other signers.
  - **Other people copy and paste** (owner, 2026-12-03: no chat integration; the cards, Send in Chat, the signers' chat and whose turn it is, built the
    same day, are gone). `MultisigText` makes the text of a key, the wallet and a transaction (a `#` line saying what it is, then the code, for any chat or note)
    and reads it back with words around it, broken over lines or with curly quotes. Don't draw these in chats or link wallets to one.
  - Its questions and notices are the app's panel in the middle of the screen, never an alert (owner, 2026-12-03: `panelQuestion`, `panelNotice`, ActionSheet.swift).
  - **Setup** (`MultisigSetupView`) first asks where the keys are: One KasSigner Several Seeds, Several KasSigners, Someone Else Is Making It (copy your
    key, paste the wallet they send back) or It's Already Made. Each shows numbered steps in KasSigner's own menu names. A wallet waiting for other people's
    keys is kept (`MultisigManager.draft`), since collecting them means leaving for the chat. Signatures come before keys, as on the unit.
- **Cold Storage quantum addresses** (owner, 2026-11-25: "matching what hot wallet has"):
  KasSigner v1.1's KCC-3 addresses ("Pay-to-Public-Key-Hash via P2SH", `<P> OP_CHECKSIG` at
  `m/22'/111111'/0'`, the same scheme and path as the hot wallet's KIP-22 quantum addresses). A
  unit never exports a `22'` kpub (it would show the keys the addresses hide), so each is added
  by scan or paste from the unit's address screen (the account screen's + > Quantum-Protected
  Address, `ColdQuantumAddressAddSheet`), with the unit's address number optional
  (`ColdStorageAccount.quantumAddresses`, `ColdQuantumAddress`). They list after the regular
  ones at index `ColdStorageManager.quantumIndexBase` + position (labels, hidden flags), with the
  hot wallet's shield (slashed once spent), Edit Address Number (number and Receive / Change
  chain; the hint sends the real chain), Stop Watching (confirmed when it holds coins), its own
  section in Address Visibility (kept out of Generate More and the regular pager), and they're
  watched for Received KAS. A send from one goes as KSPT 0x06 (`KsptCodec.encodeUnsignedV6`, a
  0x46 KCC-3 hint when the number is known, no redeem: the unit supplies it; "Sign Without the
  Address Number" re-encodes with no hint); regular sends stay 0x01, which every KasSigner reads.
  **The unit replies to 0x06 in its v1.1 QR frames** (`0x1B`, format, index, total, tag, frame 0's
  digest, SHA-256-checked; `QrFrameChunker.Accumulator` / `V11`, beside v1.0.7 frames). The reply
  must carry `<P> OP_CHECKSIG` for every input, hashing to the input's address, and no covenant
  records (`broadcastSigned`). Priced with the 101-byte signature script. A quantum source
  spends **every** coin it has (up to 32, else the rest is named), never leaves change on itself
  (refused, as the hot wallet's IOS-104), and sends change to an unused quantum address of the
  account, change-chain #0–4 first (the only ones the unit marks as change; any other it shows
  as a payment, and the signing step says so and names it). The pick is probed fresh, never one
  whose key a spend revealed, reserved for the session and marked used once broadcast. Compound
  moves the coins to such an address. Needs KasSigner v1.1 or later; KsptCodec's 0x06 is checked
  against KasSigner's spec/vectors/v110/sdk (sweep and single requests byte-identical).
- Push registration sends `"app": "k"` (K takes every push kind: chats, groups, KaPost, rooms,
  Received KAS, .kachat) and `watch_only_addresses` (spending and notifying Cold Storage
  addresses; empty with Address Activity off), both in the change signature. The server side is
  kachat-indexer `docs/K_ALL_IN_ONE_PUSH.md`. The extension shows `name_event` pushes; a tapped one
  opens .kachat, a tapped `address_activity` push the address's history.
- Unfinished `.kachat` claims resume on every activation and reopen their sheet
  (`KachatRegistrationPresenter` on MainTabView); the expired-names banner is on the Wallet tab.
- **Expired usernames** (owner, 2026-11-27: "make sure no one misses it"). A name of yours in grace
  (expired, not yet lapsed) shows everywhere until it's renewed:
  - `KachatExpiredNamesModel.shared`, loaded by `DockBadgeSync` in MainTabView (on appear, every
    registry change, the app coming back), so it doesn't wait for the Wallet tab.
  - A red dot on the dock's Wallet (`AppTabBadge`). It's not dismissible; only the Wallet banner's
    X hides the banner.
  - "1 Expired" in red on the Your Usernames card.
  - The name's card reads "Expired: Renew Before Grace Ends" in a red pill
    (`DomainNameCardView(badgeIsWarning:)`); the detail page's status pill is red.
  - Notices: the indexer pushes renewal-open, 3 and 1 days before expiry, and expired, to the
    chatting address only. `KachatNameReminders` schedules every reminder for names on other
    addresses or with push off, and for every name the two push never sends: a week before grace
    ends (mainnet) and the last call a day before. The Profile bell gets a row for each.
  - Debug builds launched with `KACHAT_FAKE_EXPIRED_NAME=<name>` show a fake name in grace, to
    check the look (not in the bell or reminders).
- KaPost indexer answers are size-capped and sanity-checked. KaPost notifications work like X
  (owner, 2026-11-25): with push registered, the push is the notice and asks for a poll
  (`pollSoon`); K also polls when it opens or comes back, when Profile (the bell) shows, and every
  5 minutes as a safety net. Without push, on every foreground beat. Markdown links are parsed in linear time.
  The indexer lists a K reply twice (a reply, and a mention of the parent's author, which K signs): the poll and the bell keep one
  row per action, the reply (`KaPostsAPIClient.oneRowPerAction`, owner 2026-12-09: its mention row rang again after the reply's push).
**Rules from the release audit (2026-11-27, AUDIT_RELEASE_2026-11-27.md):**
- Received Kaspa and kUSDT go in the bell whatever the app-wide switches say; those decide only the
  ping. An address whose own notifications are off (or a Cold Storage account with Alerts Off) is
  left out of the bell too (owner, 2026-12-01, `listsInBell`), still marked handled. Sound and haptic
  only with a banner. Every own address has a catch-up floor
  (`addr_activity_floors_<wallet>`, the chatting address its own key): a quiet address's first
  look only sets it, so no old receive is ever filed. The catch-up reads 3 transactions per
  address; REST full transactions are shared for 30 s (`FullTransactionCache`).
- An increase the catch-up can't find in the address's newest history is checked against the coins
  the address holds (owner, 2026-12-01, `announceUnattributedCoins`): coins whose transactions
  were all handled already file nothing (the balance only read low once and came back; it filed
  the same "Balance increased" twice), a new coin's transaction is read (your own change is never
  news, anything else is a Received row), and only an unreadable one leaves "Balance increased",
  once, its coins marked handled.
- Kept payment notices are sent only from their owner account, and only sent ones are removed. A
  spending-address chat payment whose send got no answer sends its notice when it settles
  (`owedSpendingNotices`, in memory). A late Send Dollars report after an account switch is
  dropped. A kUSDT notice's covenant id is confirmed on the node while the coin is unspent.
- Sums of REST amounts use overflow-checked adds; a transaction that overflows is skipped.
- Site signing (`KaChatSiteWallet.signMessage`) refuses any text in KaPost's signing shapes
  (action prefixes, `<64 hex>…`, `<base64>:[…]`): 4001, no sheet. Connect still defaults to the
  Chatting Address (owner decision pending; long term, domain-separated KaPost signatures).
  Kasshi's maybe-sent hold is kept by account and site, so closing Kasshi doesn't lift it.
- Card buy: a permit is capped at the order's amount +1% when K knows it (asked once); not
  refused when it doesn't, since the page asks before the card is charged.
- Shortcuts: Get Messages, Send Message and Send Audio confirm first, as payments do.
- Battery: the 1:1 sweep, the group pass (also with a group open), the unnamed-identity sweep and
  KaPost's new-posts check all sleep to `ForegroundBeat`. With push reliable, push-covered rooms
  and (when every group is pushed) the group pass run every 5 minutes, and the inbox read every
  second beat. KaPost's chain fallback streams blocks only while Posts is on screen and the path
  isn't expensive; timeouts within 30 s of a network change don't count as an outage. Coming back
  from `.inactive` (Control Center, the shade) skips the heavy foreground block; App Group syncs
  write only changed values.
- UI: while typing in a 1:1 chat, Back is K's own button (`backStandsIn`), one tap. Hiding the
  system Back turned the edge swipe off; `SwipeBackEnabler` (ChatDetailView.swift) turns it back on
  while typing (owner, 2026-11-28) and makes the list's scroll wait for it, else it started and lost.
  Kaspa Hub's menu is always in the view tree, taking taps as soon
  as it opens. KaPost covers close through UIKit with no animation after the slide
  (`kaPostsSlideCover(closes:)`). Your reply to your own post joins its thread at once
  (`extendSelfThreadChain`). Address cards show "0 KAS" for zero; the Wallet card's fiat has 2
  decimals. Choose an Address lists regular addresses, then quantum ones with their tag. Settings
  lists Posts alphabetically. Chats rows take the day and locale as inputs, so times and previews
  follow midnight and a language switch. A room's first open settles at its newest message.
- Release: `KACHAT_IS_RELEASE = YES` and `KACHAT_BUILD_NUMBER = $(CURRENT_PROJECT_VERSION)`
  (Version.xcconfig). The Explorer shows "–" in Release where it had demo numbers.
**Rules from the 2026-11-28 audit (AUDIT_2026-11-28.md):**
- The fund button stays while its Buy flow is open (`FundOrBalance`, `BuyKaspaFlowPresence`), so
  Kaspa landing doesn't close the screens it opened.
- Posts off means every Posts path refuses: `show` / `openHubSection`, pending deep links
  cleared, every `kaposts_notify_*` sent false and the App Group's kinds empty.
- Revealing an address hides it only when that call newly revealed it
  (`revealSpendingAddress(shown:)`); never re-hide an address the person picked or showed.
- Address pickers read `recentSpendingAddressList()` (the live list, reused 20 s, cleared on any
  hide, label or reveal); screens that must be current call `getSpendingAddressList()`.
- A send acted on by index refuses when that index's address isn't the source's. ChangeNOW
  sales send a `refundAddress` (the regular address sold from, else the Chatting Address).
- `SwipeBackEnabler` restores UIKit's delegate however it goes away and refuses mid-transition.
- Short language detection: Hangul jamo alone offers nothing; 2-3 non-Latin letters need 0.5 for
  the language (variants summed); a detection redraws a room only when it now offers Translate.
- The used-address cache lives in memory with coalesced writes, per account since 2026-12-10 (`kachat_used_addresses_v1_<account>`,
  newest 20,000, removed with the account).
**Buy kUSDT** (owner, 2026-11-29) first asks "How do you want to pay for kUSDT?": Pay with Kaspa
(the address step, then the order) or, on mainnet, Pay with Debit Card (`BuyKaspaView(kusdtOnly:)`:
the card purchase titled Buy kUSDT, ending at "kUSDT arrived on your address." with Done, never
Swap to Kaspa). Buy Kaspa with kUSDT never blocks its address step; with no kUSDT on the address
the order's Buy Kaspa is off, with Buy kUSDT offered (`lacksKusdtToPay`).

**Manage Addresses only grows when you add an address** (owner, 2026-12-01: "It should only add
an address to my list if I explicitly added one"):
- It starts with just the Chatting Address (owner, 2026-12-17): Address #1 is hidden once per account (`hideFirstAddressOnce`)
  until it holds something, and is the first regular address given out on an account made here since (`isUnseenFirst`).
- A send, tip or chat payment from a spending address takes a new change slot only when it empties
  the source (every coin it holds is an input: `sendEmptiesSource`). Then the new address takes the
  old one's place (`WalletManager.replaceSpendingAddress`: its name, primary and Tips From move,
  and the old one hides); a quantum source always works this way. A regular source that keeps
  other coins gets its change back on itself, so no new address appears. Fee estimates make the
  same choice (`SendFeeEstimate.spentOutpoints`). An unknown outcome reveals the slot hidden.
- Fresh addresses K hands out (Receive, Request Payment's Fresh Address, card buy, swap payout,
  probe-skipped slots) stay hidden until paid, then show (`raiseQuantumChainEndHidden`,
  `hideWaitingReceiveAddresses`).
- A one-time cleanup per account (`kachat_spending_autoCleanupV1_<wallet>`) hid the empty, used
  addresses already there, except the primary, Tips From, kUSDT and .kachat-name addresses.
  They come back through Address Visibility.

**A send that doesn't go through fast** (owner, 2026-12-17, `SlowSends`, Views/Shared/RaiseFeeView.swift):
- The sending screen stays on Sending until a node shows the payment in a block, 10 seconds at most. Still only waiting (a node holds it: never from a failed
  read) it says **Still Waiting**, with Raise the Fee and Leave It, and turns to Sent by itself. Raise the Fee is the Review again with the usual fee controls,
  a suggested fee filled in; only the fee can change.
- The raised one is the same payment with the same coins (`NodePoolService.replaceTransaction`, the node's `SubmitTransactionReplacement`, in gRPC and wRPC), so
  only one of the tries can ever land. **Never raise a fee by sending a new payment with other coins.** The extra comes out of what's left over, or out of the
  amount when nothing is. Refused once something sent later spends what's left over (`isSpentOn`): that would be dropped with it.
- Whatever names a payment by its id follows the try that counts (`follow`): the chat's row (id and amount in one change, or an open chat doesn't redraw), the
  notice to the other person, a tip, a gift. A new thing that keeps a send's id goes there.
- Payments with no such screen (a chat's, gifts) ring after 25 seconds (thread `slow-sends`), have a row in the bell, and say it on the payment's details and the
  gift's QR screen. One left with Leave It gets a quiet row only. One no node holds after an hour, its coins unspent, is said not to have gone through.
- Not for vault actions (they pay the market's rate), websites' sends (they were told one id), Cold Storage, multisig, kUSDT or messages.
- Coins a send spent are remembered across a restart (`saveSpentOutpoints`), never those of a send whose outcome is unknown.
- **To test it**: a private testnet-10 `kaspad` (rusty-kaspa, `--override-params-file` with `skip_proof_of_work`, `--utxoindex`, a second one as its peer) mined
  by RPC, K pinned to `ws://127.0.0.1:<port>`. No blocks, and every payment waits. Its history isn't on any REST server, so "used" can't be known from there.

**Two phones with the same words** (tested 2026-12-17): vaults made, filled, ended and deleted on one show on the other. An Inheritance Vault whose whole backup
was taken back, and that's empty, leaves the other phone's list (`forgetDeleted`, seen twice). Receive looks at the backup on chain every time, both kinds. A
fresh address is asked of a node too, not only of its history (`freshAddressUsedState`). No handshakes with no indexer either, as on testnet (`inboxSupported`).
A withdrawal a node no longer has isn't `waiting` any more (`Hold.goneAt`, `left`): no Cancel, banner or dot, and with no history to say where it went `settleByNode`
looks for its Kaspa at the places the contract lets it go.

**Mining rewards** (2026-12-17): the Chatting Address spends ones old enough. Read its coins through `ChatService.ripened(_:)`, which unmarks those; any still marked
`isCoinbase` is too young and is left out.

**Quantum-safe private chats** (owner, 2026-12-19: sending on, mainnet and testnet; on main since the merge; QUANTUM_SAFE_CHATS_BUILD.md):
- Keys come from the words, tied to the chatting address (`QuantumSafeKeys`); each account puts one key record on chain, once,
  silently (`publishQuantumSafeKeyIfNeeded`, about 0.013 KAS). The next text to someone with a pinned record carries a setup;
  from then on everything in that chat, both ways, is sealed with its key (`QuantumSafeSealing`, inside the builder's one
  sealing point). **Never back**: once a chat has a key, K never sends that person today's encryption again.
- Every 1:1 decrypt goes through `ChatService.openSealed` / `openSealedSent` (a quantum-safe type first, then ECIES), with the
  other side as `counterpart:` and the transaction's `txId:` (`QuantumSafeLedger`, what the chat shows). A new decrypt path
  passes both.
- **Groups** (owner, 2026-12-19: automatic, and refuse): a group is quantum-safe while its current epoch's keys went out
  the new way (`QuantumSafeGroupEpochs`): each member's copy a box (type 4) to their published key, the admin's own
  self-sealed, a random root (never from the seed). New groups are when every member has a key; the admin's others turn
  so by themselves once everyone has one (`upgradeGroupsToQuantumSafeIfReady`); a quantum-safe group refuses anyone
  without a key. A new group control message goes through `sendControlPayload(group:)`.
- A group is marked quantum-safe only from what only its admin could have sent the way only a quantum-safe group sends it:
  on the admin's own devices its own self-sealed copy (type 3), on members' a box (type 4), never a box on the admin's
  (anyone can box a root the admin signed; audit 2026-12-19). In a group that isn't quantum-safe, control messages to this
  account itself stay today's way: K Desktop and K Android on the same words read them (sealing them type 3 was tried and
  undone the same day, as it marked ordinary groups quantum-safe and locked the admin out of membership changes).
- Messages in your own chat (Your Address) are self-sealed (type 3). While the saved chat keys can't be read (locked),
  nothing to one person is sealed: the send fails with "Unlock your phone" rather than go today's way
  (`QuantumSafeChatKeyStore.cannotReadNow`). A sent setup is followed until it's on chain (`QuantumSafeSetupWatch`): one proven
  not to have landed (the REST API says it isn't there, no node holds it, and a node still lists a coin it spent as unspent;
  three times over at least half an hour) takes its key with it. Absence alone never does: a REST API behind would cost a good key.
- The push extension tells a quantum-safe message to someone else by its alias: the app shares each contact's incoming
  aliases (`SharedContact.incomingAliases`), and one on another alias stays silent, as today's way always was.
- **Gift request notes** (owner, 2026-12-19: "should close that gap"): a box to the owner's published key no longer fit
  under version 1's 0.0025 KAS fee cap, so links have a second pot, `contracts/gift_request_pot_v2.sil` (MAX_FEE 0.005 KAS,
  nothing else changed; `GiftRequestPot(version: 2)`, `headV2`). Someone asking uses version 2, the note a box, when the owner
  has a key record, else version 1 (`GiftRequestAsker.pot(for:)`; a request already started keeps to its pot, `potVersion`).
  The owner's K turns its link to version 2 once a read finds its own key on chain (`confirmQuantumSafe`), reads both pots,
  and moves version 1's Kaspa over (`moveOver`); Take Out empties both. Phone marks and Asked Before stay keyed by version 1's
  address (`linkKey`). The push extension can't open a box: a version 2 note rings the generic line. Spam can now burn about
  3.6 KAS a day at most. Check changes with `GiftRequestSelfTest` (it compares both versions to silverc) and
  `scripts/gift_request_check`. K Android and K Desktop ask version 1 only, so they meet an empty pot until they learn version 2.
- Not covered, by design: handshakes and chat aliases come from today's chatting keys (`DeterministicAlias`), so who talks to
  whom isn't hidden from a quantum computer; what is said is.
- K Desktop reads them from 5.6 (21), K Android from 5.6 build 5. The browser extension and any older K don't: "[Encrypted message]".
- **What an older K read past** (2026-12-21, found by K Desktop): it couldn't open these and moved its cursors past them, the setup
  with a chat's key and a group's boxed key included, so 5.6 never asked for them again. Once per account (`kachat_pq_caught_up_v1_`,
  set only once that sync's messages are saved) a full sync reads every chat from 2026-12-18 both ways, and payments for memos
  (`quantumSafeCatchUpFloor`); groups walk their control streams again and re-read a group whose key moved on
  (`beginQuantumSafeCatchUpIfNeeded`). Never by moving cursors back: a chat poll under way moves them on again, and a first
  contact's chat has none. A row not in memory needs `keepReadAgain`: the store keeps text it already has. Messages waiting
  for their chat's key are remembered over a relaunch (`QuantumSafeChatKeyStore.waiting`). A new sealed type starts this over
  with a new key and date.
- `advanceSyncCursor(from:)` takes where its read began: a cursor rewound while that read was on the network stays rewound. A
  message already held readable is still opened when it's a setup whose key isn't known (`learnQuantumSafeSetup`).
- Check any change with `QuantumSafeSelfTest` (`KACHAT_PQ_TEST=1`, both paths with `KACHAT_PQ_BUNDLED=1`), the vectors and
  `scripts/quantum_safe_check`.

**Rules from the whole-app audit of 2026-12-29 (fixed 2026-12-29, AUDIT_2026-12-29.md; tried in the simulator, not on a phone):**
- **A number from somebody else never goes through a plain `UInt64(…)`, `Int(…)` or range**: `UInt64(exactly:)`, bounded by `KsptCodec.maxSompi` for amounts,
  and checked again when it's read back from storage. The same for a time difference (a clock can be set back).
- **A received sound file reaches Apple's player only through `ReceivedAudioCheck`** (`isPlayable` by its bytes, never the type its sender names, then `opens` on the file): CAF and AU never
  play. Lengths shown go through `ReceivedAudioCheck.lengths`. A new format is added there, and tried with damaged files first.
- **Core Data saves go through `guardedSave()`**: with the store swapped mid-sync it raises an exception Swift can't catch.
- No text tells anyone to swap or buy in K while `nativeExchanges` is off (App Review 3.1.5).
- Usernames says "Coming soon" only where names aren't launched: connecting is a spinner, unreachable says why and pulls down to try again.
- An edit begun somewhere else gives the first chat its typed text back (`TextBeforeEdit.take`; saved, so K closed mid-edit opens with it, never the edit's text), and an edit's text is that chat's draft from the start.
- A group's newest message is `GroupChatService.newestMessage(in:)`, never `.last`: a catch-up can put older ones after it.
- A Kaspa Hub section that isn't offered everywhere goes through `DockLayout.isOffered` (its page, Settings and the dock).

**Rules from the whole-app audit of 2026-12-28 (fixed 2026-12-28, AUDIT_2026-12-28.md; tried in the simulator, not on a phone):**
- **One block for everything**: `ChatService.isChatBlocked` is Rejects and Posts' and rooms' blocks together, in private chats and the push extension
  too. User Info has Block / Unblock; Settings' Blocked lists both. A new place that blocks or asks goes through it.
- **A payment read says whether it's whole** (`PaymentFetch.complete`). One the server cut short isn't a failed sync: its window stays owed, saved per
  account (`paymentCatchUpSince`), read again 10 minutes on from where it stopped (`paymentHistory`), and goes only once those payments are written
  (`paymentsCaughtUp`).
- The backup owed and the six-month check are in the Keychain too (`AccountBackupStatus`): a reinstall keeps them.
- **A username transaction's fee counts storage mass** (`Env.countsStorageMass`), as vaults and Cold Storage do; one somebody typed is paid as typed.
- Someone taken out of a group is told: `gctl_removed` (MESSAGING.md, "Removed from a group"). The group stays to read; `isRemoved(from:)` stops every
  send, reaction, edit and the push registration, until a newer root adds them back. K Desktop and K Android ignore it until they learn it.
- With K open, group pushes are judged by the group, never by its sender's private chat, and `group_requests` rings. A push K drops takes back its
  arrival (`InAppBanner.forgetPushArrival`), so K's own banner can say it.
- Every address scan goes through `everUsed` (Cold Storage's and an Inheritance Vault's history too), one part at a time over the whole app (`inTurn`). A look
  that couldn't read the history is partial (`OtherWalletFunds.isPartial`): it never says "nothing" and never forgets what was found.
- A sealed message counts only from the chat key's own other side (`QuantumSafeReader.isFrom`, the push extension's too).
- A screen over a profile or Bookmarks needs a cover of its own there (`profileEngagementTarget`, `menuEngagementTarget`): the feed's can't show over it.
- Trestly's page moves with `history.pushState`, which no navigation delegate sees: `keepOffCardPurchase` watches its address.
- One staged thing at a time: Edit drops a staged payment and a payment drops an edit, or Send pays with the edit as its memo.
- The once-per-account look for chat keys ignores Message Retention (`contextualSince`): a chat's key is in one message.
- **An edit keeps what was typed before it** (`TextBeforeEdit`): back once it's cancelled or sent, never with the tap on Send (a second tap would send it).
  Text K puts in a composer itself (a draft, an edit) asks for its fee: only typing calls `onTextChange`.
- A cover over a cover is closed by SwiftUI (`onBack`), not UIKit, and a sheet with a Back of its own gets its own `\.kaPostsBack`, or one Back closes two.
- A panel's choices must all be in view: two-line names (accessibility sizes) only when everything fits, as a must-answer panel's way out is its last row.
- An arcade game's Done asks in a round with a score; a new game sets `ArcadeRoundScoreKey` and pauses on `\.arcadePaused`.

**Rules from the whole-app audit of 2026-12-26 (fixed 2026-12-26, AUDIT_2026-12-26.md; built, not tried on a phone):**
- **The push extension can't hide a push**: left empty, iOS shows the server's own text (dropping one needs Apple's filtering entitlement, which K doesn't
  have). So a push K means to hide becomes "K" / "Quiet update" (`quietNotice`, `k_quiet`): no sound, no badge, one at a time, never shown with K open,
  removed when K opens. The push service should leave out what it can (INDEXER_HANDOFF.md 2026-12-26).
- **Writing to someone, or something new from them, clears their deletion mark** (`acceptChat`, `syncInbox`, `addMessageToConversation`): what was deleted
  stays deleted. A deleted bot stays deleted until it's added back or written to.
- Import looks at every searched address's last use (`AddressActivityService.lastActivity`), not only #0's, and puts first an address already an account on
  this phone, else the one K wrote its notes from (`likeliestMovedAccount`), since choosing another Chatting Address is gone.
- Cold Storage works Max and Compound out again when the fee or the coins change (`usedMax`, `feeRateChanged`), as every other send.
- Search lets go of what it read when the field is empty, and reads again only once a message store saved something (`isStale`), or after 10 minutes. Media
  never comes out of the group store for it (`messageRows(maxBytes:)`).
- A room opens at a found message from its own store (`showHeldMessage`, `foundFloor`), never by paging the indexer to it.
- No reply to a message still Sending or Failed: a reply names its transaction, and it has none yet.
- `UTXOsByAddress.filled` / `group` wherever coins are matched to addresses: a node can leave the address off.
- Link previews load at most 6 at once, a picture that failed waits 3 minutes, and in Low Data Mode a tap loads them.
- A question from a card inside a list goes through `KaPostPanel.shared.ask`, over the whole window: a `.panelQuestion` on the card has only its room.

**Rules from the whole-app audit of 2026-12-21 (fixed 2026-12-21, AUDIT_2026-12-21.md; code only, nothing run):**
- A payment whose outcome is unknown never stays staged in a chat's composer: its card goes, so Send can't build a second one from
  other coins. A payment SlowSends gives up on (its coins all unspent, the built-in REST API not saying accepted) loses its chat row,
  here and in the store, and a gift request it paid waits again.
- Cold Storage prices coin control on max(compute, storage mass), and asks "Use a High Fee?" again when the built fee is above the
  one agreed to. Multisig fees are priced the same way.
- A vault coin on a hold address that didn't come from the vault is a quiet stray card (`Hold.stray`): never counted on hold, never
  a red dot, never blocking Delete or Reset, movable with Put Back or Send to Safe Address. Put Back reads where the vault is first.
- Group late-root re-reads await the lowest epoch turned away, within 8 of the current one, and the next lowest behind it
  (`groupsAwaitingLaterRoot`): a member's made-up epoch can't hide a real one. A quantum-safe group root is HKDF of the admin's
  quantum-safe root with the group, epoch and roster (never the group seed), so the admin's devices agree; one a device can't derive
  is waited for, never seed-derived. The automatic upgrade throws rather than make an ordinary rotation.
- A catch-up request is folded into a running pass only while that pass hasn't begun reading; opening a group also skips one within
  30 s of a pass, as its own poll reads it.
- Quantum-safe key pins are files per account (Application Support/QuantumSafe/KeyPins), at most 1,000, removed with the account.
  The catch-up's read-again set and refiles are saved before its done flag; its memo read must be complete.
- A wallet-only account still sends, hands over and reads what its words scheduled on Posts (`KaPostsScheduledStore.sendsScheduled`).
- Still Waiting looks every 5 s for its first 20 s, then on the shared beat, only while K is active.

**Rules from the whole-app audit of 2026-12-20 (fixed 2026-12-20, AUDIT_2026-12-20.md; code only, nothing run):**
- A group is marked quantum-safe only from a root whose admin is the held group's admin (a held invite's mark is kept by group and
  admin, and moves to the group only when that invite is accepted). A root raising an epoch that rows were turned away for re-reads
  that group's message lanes (`rereadGroupMessagesAfterLateRoot`). Paid group catch-up sends run only while K is active.
- Raise the Fee: the new try's `payment_notice` names the one it `replaces`; a notice for a lost try is dropped (MESSAGING.md).
  Every payment notice is sent by the account captured before the send's first await (`owner:`), kept when the account changed.
- A new Message Requests state starts at 2026-10-01 (`ChatRequestState.shipped`), so a restore never grandfathers strangers.
- Sync cursors are saved only after the batch's messages (`cursorsOwedAfterWrite`); a failed store save keeps the dirty set.
- A Timed Vault hold whose stop (Put Back, Cancel, a sweep or escape) was tried is never let through by K itself (`stopTriedAt`,
  `letsThroughBySelf`): it waits for Send It.
- The push extension rings a v2 gift request box at most once per 30 minutes (`shared_gift_request_box_rang_at_v1`) and honors an
  address's own mute and Cold Storage Alerts Off for `address_activity` (`shared_receive_silenced_v2`, per account, `shareSilencedReceives`).
- AVFoundation gets a link's URL only after its host resolves to public addresses; every preview fetch, HEAD included, goes through
  `fetchCapped`. Address Book photos are kept and decoded at 384 px at most.
- Gift and invite links and the testnet Recovery Phrase go on the clipboard for this phone only, with an expiry. A Kasshi connection
  is for the host that made it.
- The bell, arcade bests and Trestly's bell list go through `SavedList`. Translations are dropped when K's language changes.

**Rules from the whole-app audit of 2026-12-17 evening (fixed the same evening, AUDIT_2026-12-17-2.md; code only, nothing run):**
- A waiting payment is called dropped (`SlowSends.dropped`) only after several looks over more than 15 minutes, and its coins are released
  (`releaseSpentOutpoints`) before they're marked to lead the next pick. Never decide a payment is gone on one read.
- Raise the Fee: `replaceTransaction` keeps each node's verdict; `raise` re-reads the payment after its look, withdraws the first try's
  offered change before the replacement goes (`withdrawOfferedChange`, restored on a refusal), keeps every try's id, and while the answer is
  unknown leaves what names the payment on the try before (`Pending.follows` / `shownId`) until `done` follows whichever lands. A swap
  deposit's amount never changes (`keepsAmount`).
- Unverified payment-notice bubbles are checked again on sync (`recheckUnverifiedNoticeBubbles`) and removed only when false, or a day on
  with no node holding them on two looks.
- Every Core Data batch delete in MessageStore goes through `guardedBatchDelete` (`KCatchObjCException`).
- Card buying for a country where it's hidden only resumes an order under way (`DebitCardBuy.canStartNew`, `offersKusdtCard`).
- A Timed or Inheritance Vault's "just sent" times are saved, and an Inheritance Vault is forgotten as deleted elsewhere only once this phone
  has seen its marker on chain (`markerSeen`).

**Rules from the 5.6 audit (fixed 2026-12-17, AUDIT_2026-12-17.md; tested by hand on testnet-10, which was busy):**
- **A fee is judged by the larger of a transaction's two masses** (rusty-kaspa `calculated_feerate`): a 0.2 KAS coin carved out of a larger
  one counts about 50,000 grams, not its 2,000, so at the least fee it waits for hours on a busy network and blocks its address
  meanwhile. Vault payments go through `WaitingPeriod.priced(_:feeRate:storage:)` at `networkRate(within:)`, the node's own curve, and pay the
  least on a quiet one. K's other sends start at the least at Normal (owner, 2026-12-17: "the minimum should
  always be there"), and one that doesn't go through fast can have its fee raised (next rules).
- **No vault, of either kind, takes Kaspa in before its whole backup has been seen on chain** (`backedUp`, `Deposit.backingUp`, `Failure.backingUp`): K said
  Done with none of the 35 coins in a block, and after a reinstall the vault couldn't be found. Receive waits and opens by itself.
- A payment to a temporary address is remembered until it lands (`fundings`, `onItsWay(to:)`, Inheritance's too): a try again waits for it and never pays twice;
  a setup isn't given up, nor its debt forgotten, while one is coming; `checkFunds` looks at old temporary addresses once an hour.
- K lets through by itself only a withdrawal **started on this phone** (`Hold.startedHere`). Any other says so on its card, warns whenever it's still there, and
  waits for Send It; gone before it was seen, it rings once. A vault that reads as empty is looked through on a node, all 1,000 addresses.
- The addresses of deleted vaults are kept, and every send in K refuses them (`InheritanceManager.refusal`, with ended ones).
- Backup coins are read with strangers' coins beside them (`InheritanceData.read`, as `VaultData.read`). One that can't be read is never sent back unless this phone
  began it.
- What others leave an account never crowds out its own (`remind`: 12 of its own, 4 of theirs), and one over 1 KAS that's over is told once, on the dock too.
- A wallet-only account sends the push service no `watched_group_ids` at all (`groupIdsToSend`): with them, even none, every registration was refused. Its
  kind is in the Keychain too, so a reinstall keeps it.
- Address #1 is given out only on an account made on this phone since this build (`isUnseenFirst`); on any other it may have been shared.
- A payment to a temporary address is never topped up while one is coming, and one with no answer is followed by its txid.
- Coins that come back go to a fresh quantum address (`homeForReturns`; nil, tried again later, when none can be checked), never the fullest regular one, and one
  that already holds Kaspa isn't fresh (`freshTakeOutAddress` asks a node).
- Receive on an Inheritance Vault reuses the day its Kaspa ends only with half the limit left: whoever it's left to could have put 1 KAS on one ending tomorrow.
- Timed Vaults has a Safe Address card while it holds Kaspa (`onSafe`, in Covenants' total too). Profile's bell says when an Inheritance Vault was claimed (`tellClaimed`).
- Deleting K keeps the accounts' keys in the Keychain: the saved accounts list is rebuilt from them once per install (`recoverSavedAccounts`), names kept there too.
- `SendStepScreen`'s buttons have no bar (owner), but the list fades out before them and can't be tapped through.
- Testnet's REST server takes 13 to 27 s for over 100 different addresses (mainnet 1 s): never make a screen wait for it with nothing showing.
- From ticks an address by itself only once the nodes say it's the only one holding Kaspa (`OwnAddressList.onLoaded`); one whose balance couldn't be read is said.

**Rules from the seventh whole-app audit (fixed 2026-12-10, AUDIT_2026-12-10-7.md):**
- Fix passes change the least code that removes the risk, and a change that causes a High is undone before more is piled on.
  After a pass builds, an independent reviewer reads only that pass's changes before it's called done.
- The root `openURL` opens only http(s) and mailto outside K (`isSafeExternalLink`); K's own schemes go to `handleIncomingURL`
  (never `kachat://share` from content); TopSheet and panel hosting controllers get it too (`KaChatLinkRouter.rootOpenURL`).
- Sign-in-first for Kasshi is for kasshi.io and www only; other subdomains use their own Connect sheet.
- Delete Account's Total Balance reads the chatting address on the active network plus derived addresses in chunks of 500,
  35 s at most; an empty answer only REST gave is "Couldn't check".

**Rules from the sixth whole-app audit (fixed 2026-12-10, AUDIT_2026-12-10-6.md):**
- Incoming 1:1 messages and payments are filed exactly as released (shown at once; a push proven forged is dropped, as before).
  Nothing about a sender being checked or verified shows in the app (owner, 2026-12-17: it only confuses people): the orange "Sender not
  verified" and the background check behind it are gone, so don't add either back. The extension names a 1:1 sender
  only with the built-in push server (`shared_push_server_is_builtin`). Public room authorship rests on the indexer by design.
- A ChangeNOW deposit or kUSDT trade is "not sent" only while a node still lists every coin it spent unspent; else it's
  never offered again. A lost submit answer is "sent" only on node evidence or the built-in REST server. Unknown-outcome
  coin marks are saved per account for 24 h (`kachat_unknown_outcome_coins_<account>`).
- A gift's or invite's named giver isn't checked (the sixth pass's check flagged real gifts sent from spending addresses and
  every invite, and was undone): giver forgery is a known Low needing a signed-funding design, in K Desktop and Android too.
- kUSDT Discover runs only for accounts that ever held kUSDT, or from Manage kUSDT (`userAsked`).
- **kasshi.io links open in K** (owner, 2026-12-10): any https link to kasshi.io or a subdomain (`KaChatSiteWallet.isAllowed`),
  tapped in a chat (Open Link), a post or a card, opens Kasshi in K at that page (`KasshiRoute`, `KasshiSection`), asking
  which address signs in first; Kasshi's X goes back to the tab it was tapped on. A root `OpenURLAction` keeps K's own
  `kachat:` links (K Explorer's too) inside K: open content links with `KaChatLinkRouter.openAnywhere`, never
  `UIApplication.shared.open`.
- Delete Account's warning shows the account's Total Balance (owner, 2026-12-10, `DeleteAccountSheet(accountAddress:)`): the chatting
  address plus every spending address this phone derived for it (`cachedSpendingAddresses(ofAccount:)`, so a signed-out account
  works too), on the active network.
- Hot Send Kaspa and Manage Addresses ask "Use a High Fee?" past 1 KAS. `.kachat` change is kept when storage mass allows.
- Viewers over a camera or a black page are dark in either Theme (`cameraChrome`, `darkViewer`). White QR cards have a
  hairline edge.

**Rules from the fifth whole-app audit (fixed 2026-12-10, AUDIT_2026-12-10-5.md):**
- The chat-list snapshot is version 2 (reads 1 and 2): an older build never loads its media stubs. A message is a stub only
  if the snapshot loaded it this run (`ChatListSnapshotStore.isStub`), never because its text carries the marker.
- A `.kachat` claim whose commit may have gone shows Claim Started, never Failed; a refused one is marked failed and not
  resent; one open claim per name (`alreadyClaiming`). Claims reset at Log Out (`resetForSignOut`) and resume after sign-in.
- The push extension counts a group reply as yours only when `replyToId` is one of your sends (`shared_group_own_sends_v1`).
- A group change is owed to each member until their key goes (`groupRootOwed`, resent on catch-up, "Not delivered" in Group
  Info); one membership change per group at a time.
- ChangeNOW only on mainnet, and only to `kaspa:` payout and refund addresses. kUSDT trades hold background time and the idle
  timer. A price over 15 minutes old is stale (`KasPriceModel.priceIsStale`): fiat entry is off, Wallet shows "as of".
- Portfolio merges an older build's UserDefaults copy in by id, and never writes over a file it couldn't read.
- A failed first page shows its error with Try Again, never an empty state (Posts, rooms).
- ws:// nodes only on your own network (`Endpoint.allowsPlainWebSocket`, Settings uses the same rule; ATS
  `NSAllowsLocalNetworking`). Connection Status shows Push and an unusable pinned node.
- Waits that must not skip a turn while K is `.inactive` use `AppActiveGate.untilActive()` (gifts' and invites' follow-ups too).

**Rules from the fourth whole-app audit (fixed 2026-12-10, AUDIT_2026-12-10-4.md):**
- Nothing may use a required-reason API the privacy manifests don't declare (App Store Connect refuses the upload,
  ITMS-91053). For elapsed time use `DispatchTime` / `Date`, never `ProcessInfo.systemUptime` or `mach_absolute_time`.
- A web page's JS dialog (`WebPageDialogs`, ContactsView.swift) answers WebKit exactly once on every path, shows only the
  main frame of the site's own host, titled with the frame's origin, stops after 3 in 10 s, and refuses `prompt()`.
- Every saved list goes through `SavedList` (contacts, the Address Book, scheduled posts, drafts, unsent notices too; the
  Keychain's pending group invites never write `[]` after a failed read).
- Settings and localization caches carry a generation: a load that raced a save never stores the old copy.
- `currentVirtualDaaScore()` falls back to a node's profiled score only when it was profiled within 2 minutes, else nil.
- Launch reads the key and seed once; the account snapshot is rewritten only when a hash of what it holds changed
  (`kachat_launch_keys_checked_<address>`, never the secrets).
- Delete Account also removes the Diagnostics log (`CrashCapture.removeAll()`); Log Out, switches and Delete Account clear
  iOS's share-sheet suggestions (`WalletManager.forgetShareSuggestions`).
- Invites made on another device (K Desktop) are found when a username's coin moved without this phone spending it
  (`InviteManager.noteNames`), when the saved-invites book changed, on the first read of a session, and on every pull to
  refresh on Invites (`rescan()`), besides the daily look.

**Rules from the third whole-app audit (fixed 2026-12-10, AUDIT_2026-12-10-3.md):**
- A saved list is read one entry at a time and keeps what it can't read (`SavedList` in MultisigManager.swift): Cold Storage
  accounts, `.kachat` claims, Waiting Period holds, gifts, invites, swap history, Portfolio, KNS reveals, saved accounts. A
  blob that isn't a list is copied aside (`<key>_unreadable`, `<file>.unreadable`) before anything can overwrite it. Never
  `removeObject` or save `[]` over data that failed to decode. Use it for any new saved list.
- Reply quotes in 1:1 and groups show the stored original (`storedOriginal` / `loadStoredOriginal` on ChatService and
  GroupChatService), never the envelope's sender; not found, a quote with no name. A reply counts as a mention only when the
  stored original is yours.
- A group row rejected for no root or roster holds the live cursor for 2 minutes after it's first seen, then is let go.
- Pending sends are pruned only after 7 days and when not queued. Another device's sent copy takes over a pending row only when
  its text matches and it's within 10 minutes.
- Background waits use `AppActiveGate.untilActive()`, never an exit on `.inactive` (Control Center, Face ID): the `.kachat`
  driver, gift wake-ups.
- A push wake finishes within 25 s (`PushWakeCompletion`): what's left is queued for `processPendingMessages`. A txId already
  being handled is awaited, not handled again.
- Coin reads try at most 3 nodes within ~20 s, then REST; offline goes straight to REST.
- K's language sets the layout direction (`AppLanguage.isRTL`, `WindowAppearance.setLanguage`), no relaunch. Chess boards,
  the amount keypad, the send slider and window-anchored overlays stay left-to-right. Back and disclosure icons are
  `chevron.backward` / `chevron.forward`.
- VoiceOver: held bubbles expose their actions and links (`messageActions(linkText:)`); toasts are announced; icon-only
  buttons carry localized labels.
- Staged photos are downsampled on load (`ChatImageAttachmentLoader`, 3000 px max), never held at full resolution.
- `signArbitraryMessage` signs only the domain-separated hash (`.kaspaPersonalMessage`); there is no raw mode.

**Rules from the second whole-app audit (fixed 2026-12-10, AUDIT_2026-12-10-2.md):**
- The group live pass reads control before messages (the open group's poll too). A pass that rejects a row for no root or not in
  the roster holds its cursor below it (at most 10 minutes back) and doesn't count as completed, so the cursor-based catch-up runs.
  A root re-delivered unchanged is skipped; a group keeps its first `createdAt`. A group edit whose target isn't there yet is parked,
  never claimed.
- Cold Storage and multisig price from the node's fee estimate; REST is only a fallback, clamped to 10x the minimum relay fee; both
  Reviews ask `highFeeQuestion` past 1 KAS. A KNS reveal's record stays until the reveal is accepted (`revealTxId`).
- Saved lists that can hold many entries decode one entry at a time and keep unreadable ones as raw data (`MultisigManager`); never
  save over a blob that failed to decode.
- Contract spends never escalate orphans; those that move Kaspa out mark unknown outcomes. A self-send (kUSDT Combine Coins) passes
  `marksUnknownOutcome: false`.
- A screen on Wallet's stack knows it's on screen through `onScreenPresence`, never `hubSectionHidden` (always false there).
- Card edges are `KPalette.hairline`, never white strokes; text on the accent is black.
- Group and room drafts save as you type (`ComposerDraftSaver`). Group rows in Chats are value rows (`GroupChatRowContent`).
- Image and preview downloads share one session per client, the size cap as each task's delegate (`task.delegate`).
- The node pool started in the background starts paused (`initialize` reads `applicationState`).
- The notification extension handles each push in its own worker (`NotificationService().process`), so pushes on one instance never
  share state.
- `CDReadMarker` is no longer written; read state is `CDConversation.lastReadBlockTime`.

**Rules from the whole-app audit (fixed 2026-12-10, AUDIT_2026-12-10.md):**
- The message store writes a row only when something in it changed: an outgoing message's text only when the stored copy differs
  (`storedContentDiffers`), `updatedAt` only then. Reactions, edits, notices and notes the 1:1 polls read again are skipped by
  `handledSideTxIds` (per account, newest 5,000, 15 minutes) before any decrypt; an edit counts only once its target is found and an
  unverified notice is forgotten again, so both are retried. `upsertReaction` / `upsertEdit` are no-ops on an unchanged row.
- Store maintenance (prune, retention, dedupe) runs only while K is active (`AppActiveGate.isActive`), and every batch delete is inside
  `KCatchObjCException`: the build-96 crash. A loop that should rest while K isn't active awaits `AppActiveGate.untilActive()`.
- Group pages are stored in one save (`GroupStore.performBatch`). The sweep's group catch-up is skipped while the live pass completed
  within its interval (`sweepGroupCatchUpIsDue`). The hourly profile rescan asks `/identity/batch` (`refreshIdentities`).
- Indexer sessions are read under their lock (`currentSessions()`), reset once per failure generation, the old ones invalidated 10 s
  later. The HTTP/1.1 fallback cancels its connection with its caller and treats `.waiting` as failure; queue waiters are cancellable.
- Portfolio's ledger and fees are a file per account (Application Support/Portfolio/<address>.ledger.json, .fees.json), held in
  memory and written off the main thread; the old UserDefaults keys are migrated once. UserDefaults has a 4 MB limit for the app.
- Kaspa Gifts' one-time discovery keeps its derived map and resumes from the last chunk read; an account made on this phone skips it.
- Cold Storage and multisig leave coinbase coins out when the DAA score is unknown (a KSPT the node would refuse after signing);
  hot sends still let the node decide.
- Screens pushed on Wallet (Covenants) close their sheets with `.closesOnRoute`, never only `onHubSectionLeft`.
- `KaChatInternalLink.match` gives up on text over 32 KB (a post can be 25,000 bytes) or starting with `{` (media), before lowercasing or caching.
- Sums over amounts from a node or API saturate where only shown, and refuse in builders (`KachatNames.checkedSum`).

**Rules from the sixth 2026-12-08 audit (fixed 2026-12-08, AUDIT_2026-12-08-6.md):**
- A route that finds a send under way waits for it with `TabSheets.whenFree(key) { … }` (a later route or tab switch
  cancels it), never drops the target or pops what's open. Every route that pops a chat, Contacts, Settings or a no-Hub
  section checks `TabSheets.canClose` first, `OnHubSectionLeft` too.
- Something a send hands back after its screen may be gone goes through a box the screen owns (`ChatGiftLinkHold`):
  placed on appear, into the chat's draft once the screen is gone for good.
- A staged kUSDT card is per chat (`stagedTokens`); one whose answer was lost is never replaced or X'ed.
- A speed waits for its own estimate at Send in groups and rooms too (`sendAfterEstimateText`).
- A failed post takes its speed with it (`KaPostFeeChoice.failed`, `DraftPost.feeScale`); Retry puts it back.
- Discover announces what landed on addresses already on the list; one with failed lookups isn't a complete look.
- A forced invite look saves the book as seen only when the history shows every vanished coin spent.
- A REST block time of 0 is `GiftRequestManager.when`, everywhere a date is filed (Waiting Period, invites).
- K's own banners carry `k_account`, as pushes do.
- Sending to yourself is allowed (owner, 2026-12-09; this audit's L7 had refused it), except a quantum-protected address
  paying itself (`quantumPaysItself`): the send puts its key on chain.

**Rules from the fifth 2026-12-08 audit (fixed 2026-12-08, AUDIT_2026-12-08-5.md):**
- A panel's guard is set by its owner when it closes the panel, never by `onDisappear` (a tab switch fires it too). A send
  that ends with its panel gone reports to the owner (`onGiftNotice`) and closes nothing.
- A delayed action captures what it was for (the text, the chat) and checks it still holds (`fireSendAfterEstimate`).
- An error a check matches by text matches the translated text too (`isNoConfirmedInputsError`).
- A sheet that can't be swiped away but isn't sending marks itself `.idleSendSheet(busy:)`, so routes may close it.
- Account checks that need the wallet run after it's loaded (a cold launch from a notification).
- Read coins with `getUtxosByAddressesSourced` / `nodeAnsweredUtxos` wherever an empty answer decides something; the shared
  `answeredByRestOnly` flag is a fallback only.

**Rules from the fourth 2026-12-08 audit (fixed 2026-12-08, AUDIT_2026-12-08-4.md):**
- In a chat's slim steps, nothing that would make another gift or close the panel works while a send runs
  (`SendStepScreen(isBusy:)`). A send hands its result over from its own completion, with what it captured, never from a
  view's later state. A panel gone mid-send cancels only what hasn't gone (`GiftSendGuard`).
- A staged card belongs to its chat (`StagedTokenSend.chat`): shown, sent and recorded there only.
- Where an empty coin read decides something, read the source with it (`getUtxosByAddressesSourced`,
  `ChatService.nodeAnsweredUtxos`). A REST-only answer is never "empty", never 0 saved, never "already sent".
- A speed is priced from each transaction actually built (1:1 `buildAtSpeed`, groups, rooms, Posts), and its scale is
  kept by the row for retries.
- "Use a High Fee?" and "Fee Too High" are the app's panel (`highFeeQuestion`, `feeTooHighNotice`).
- Nothing closes a sheet that can't be swiped away (`TabSheets.canClose`), Posts' routes included.
- A screen with sheets of its own closes them on routes: `.closesOnRoute { … }` with each sheet's state. Add it to any new
  screen with sheets.
- Time frames are a cycle button or a choice step, never a row of pills or segments, except Portfolio's two charts (KAS Price,
  Value Over Time): a row of buttons, every range in view (owner, 2026-12-09, `PortfolioRangePicker`).

**Rules from the third 2026-12-08 audit (fixed 2026-12-08, AUDIT_2026-12-08-3.md):**
- A fee said yes to isn't asked about again at Send (`acceptedTextScale`); "Use It" from Send sends. Ask before the
  composer is cleared.
- 1:1 sends queue at once: anything awaited (balance check, the speed's price) runs inside the queued operation, so texts
  go out in the order sent. A speed is priced in `sendMessageInternal(feeScale:)` from the transaction it builds; retries
  read `OutgoingMessageFees` (fee and scale by pending id, set for every part before the first goes).
- A decrypted message is filed only in the account whose key opened it (`addMessageFromPush(owner:)`).
- A sheet a sheet opens hangs off that sheet. A routed accept captures the address (`acceptAfterFullSheet`).
- Panel questions in a kept Hub section close when it's hidden. `show(_:asTap:)` posts `.routeClosesTabSheets`;
  a tab's sheets close on it unless one can't be swiped away (`TabSheets.canClose`).
- An address handed out (shown, copied, generated, revealed fresh) goes in the handed-out set
  (`noteAddressHandedOut`), so Receive never recycles it. Quantum indexes from `verifiedFreshQuantumIndex` are already
  public (`quantumIndexBase + n`).
- An empty answer from the REST API alone says nothing: `requireNodeAnswer(_:for:)` with the addresses read
  (`NodePoolService.answeredByRestOnly`).
- `KaPostFeeChoice` is a queue per text; an undone post calls `undone`.
- A blocked address rings nothing, an opened gift or invite included.

**Rules from the second 2026-12-08 audit (fixed 2026-12-08, AUDIT_2026-12-08-2.md):**
- A staged payment has its own flag (`isSendingPayment`); Retry and every payment opener refuse while anything sends.
- A fee tier is applied by the panel's binding, never an `onChange` (setting it in code mustn't re-run it). A retry keeps
  its first try's fee (`OutgoingMessageFees`, groups' `retryFeeByPending`); a speed is checked again at Send and after a
  photo's quality changes.
- A kept Hub section closes its sheets with `onHubSectionLeft` (section hidden or a route to a dock tab), never on disappear.
- `TopSheet.present` waits out a transition and dismisses its clear layer if the sheet never came up.
- A fresh address is taken with `checkedFreshRegularIndex(for:)` (held, checked on chain, released for its own account); a
  screen showing one listens for `.freshSlotPassedOver`.
- Coin reads that only the REST API answered say so (`requireNodeAnswer`, also in estimates); `NodeAnswerWatch` turns a
  screen's "Checking…" into "No Kaspa node answered".
- A route out of Posts goes through `KaPostsDeepLink.routeOut()`.

**Rules from the 2026-12-08 audit (fixed 2026-12-08, AUDIT_2026-12-08.md):**
- A speed is a scale on each transaction's own fee (`FeeSpeed`), never a fixed fee from an old estimate: capped at Priority's
  5x, "Use a High Fee?" past 1 KAS in all (0.01 for a text). Balance checks count it; retries keep it (`retryFeeByPending`).
- A staged payment is what Send pays only while the composer shows it (`stagedPaymentShown`); nothing attaches over it; its
  memo is never a draft; it keeps the Review's warnings under the card. Message Requests keep the full Send KAS sheet.
- A Hub section closes its sheets on `hubSectionHidden`, never on disappear (a cover over it fires that too).
- `TopSheet.present` shows a real SwiftUI sheet over whatever is up.
- A read only the REST API answered is "No Kaspa node answered" (`ChatService.requireNodeAnswer`), never "nothing there",
  for sends, gifts, invites and the request pot.
- Receive holds its fresh slot while it checks it; an address holding kUSDT counts as used; a used slot is passed over with
  `passOverUsedFreshSlot`.

**Rules from the fourth 2026-12-07 audit (fixed 2026-12-07, AUDIT_2026-12-07-4.md):**
- K's own rows take no edit or reaction from anyone (`GiftRequestChat.contains`, on arrival and on load). Quiet ones are in
  `GiftRequestChat.quietSet`, left out of the unread count a load works out: never move a read cursor for them.
- A chat holding a waiting request shows whatever Who Can Message says (`holdsWaitingRequest`). View bodies read requests
  through `GiftRequestManager.currentRequests()`, never `load()`.
- `KasiaTransactionBuilder.spendableForBuild` drops REST-read coins for every builder; a REST-only read is "No Kaspa node
  answered" (`ChatService.noSpendableError`), and Coin Control greys those coins out.
- A notification's late answer gives up once the user went elsewhere (`GiftLinkWatch.Place`); invite openings fall back to
  Chats' Invites (`InvitesRoute`). The opened-gift follow naps on a continuation and ends at sign-out.
- A route's sheet goes over one already up (`TopSheet`); a kept Hub section closes its sheets when hidden. A composer closed by
  a route out of Posts drops what waited for it.
- The swap payout is checked on chain before the exchange is made; Generate never falls back past its checks.

**Rules from the third 2026-12-07 audit (fixed 2026-12-07, AUDIT_2026-12-07-3.md):**
- Coins read from the REST API (`UTXO.fromRest`) are shown, never spent: it can't say whether a coin is covenant-bound.
  Spend filters use `isPlainSpendable`.
- K's own rows never date a chat (`isMessageRequest`, grandfathering through `earliestMessageDate(excluding:)`), offer
  no Reply, React or Edit, and a quiet one is left out of the unread count (its cursor never moves for it).
- A request resume reads the pot back to its first ask, uncapped. Requests saved dated 1970 are dated now on load; the
  pot read stops at `readThrough`, never a phone-clock date.
- Receive resolves one at a time (`receiveResolve`) and asks the network only when the address is shown. Generate hides
  the slots it skips. A swap's fresh payout is checked on chain.
- A route closes Posts' feed composers too (drafts saved). Covenants pushes its screens by state, and its sheets close
  when it leaves the screen. A Kaspa Hub section new in an update never leaves no section on.

**Rules from the second 2026-12-07 audit (fixed 2026-12-07, AUDIT_2026-12-07-2.md):**
- Rows K makes itself (gift requests, gift and invite notes) go in through `insertLocalRow`: never read as an edit,
  reaction or notice (`addMessageToConversation(local:)`); the opener's own note is `quiet` (read, no banner). A chat
  holding only such rows is a request whatever its date (`GiftRequestChat.isOnlyLocalRows`), is never grandfathered,
  and is exempt from Who Can Message only while that's all it holds. Wipe and re-sync keeps them.
- The opener's "Sent you a gift" is filed from what the chain says (`refresh`, when `isOurs`), in Chats, accepted (the
  owner's spec; the second audit made a stranger's a request, the third undid it). A gift opened here is kept owed
  (`unnotedKey`) until `run()` sees its spend. Old openings (over a week) post no note to the giver.
- A tapped gift notification goes through `GiftLinkWatch.openGiftNotification`: a gift come home (`gift_event` from
  the extension, or one K announced) straight to Kaspa Gifts; an opening waits up to 15 s, for this account, for the
  opener's row. `followOpened` never cancels a running read; a restart wakes its sleep and starts over.
- Kaspa Gifts opens under Wallet > Covenants (Kaspa Hub > Covenants until 2026-12-10) (`GiftsRoute.open`, `Covenants.open`, bell target `route:covenants`);
  Wallet no longer hosts it. Covenants' screens read on the foreground beat, and not while hidden.
- A REST block time of 0 is "now" everywhere a time is filed (`GiftRequestManager.when`). `findGifts` counts only plain
  payments, ten askers a scan (named first, the rest in turn), and never accepts a deleted or blocked chat; requests in
  those are set aside.
- Receive's pointer is asked fresh (`skipSessionCache`), and Kaspa landing marks an address used
  (`handleLiveUtxoAdditions`). Quantum Generate goes through `verifiedFreshQuantumSlot`; an in-flight change slot counts
  as taken. ChangeNOW's payout picker leaves quantum addresses out.
- Push registration backs off only on the service's refusals, and the backoff resets with the account. The extension's
  gift links carry their account (`shared_gift_link_owners_v1`).
- A Kaspa Hub section added in an update starts off for someone who had all but one section off
  (`kachat_hub_known_sections_v1`).
- The machinery rooms (`PublicChatService.isReservedRoom`) can't be joined from a link or by name. The Explorer's
  own-key answer is remembered per account.

**Rules from the 2026-12-07 audit (fixed 2026-12-07, AUDIT_2026-12-07.md):**
- A gift request on the owner's side lands in **Message Requests** first (owner, 2026-12-07): an auto-added contact, not
  accepted, shown there even with Who Can Message on usernames only (askers are new); Send a Gift, a reply or Accept moves it
  to Chats. Until then a stranger to the push extension and the push registration (`isUnansweredGiftRequestChat`). A request never brings back a deleted or blocked chat. The card shows who asked (New Account ·
  @name · Asked Before) and has Ignore. Gifted from Send a Gift with a transaction, or read from the chain (owner, 2026-12-07,
  `findGifts`, as K Desktop d8f1b44): a payment from any of this account's addresses to the asker after the request, so another
  device's gift shows here too; at most every 10 minutes. Ignored stays per device.
- The pot: a lone coin is never re-spent into one coin; a split at most once in 6 hours per pot (an older K merges it back).
- Cold Storage sends are priced at their own per-gram rate (base × tier, or the typed fee over the mass it was typed for);
  a preview's fee is never turned back into a rate.
- A card buy's permit is capped only for the order the page is on (`pageSession`).
- A route out of Posts saves an open composer's text to Drafts; a post or profile asked for under a composer opens when it closes.
- Rooms are created through `normalizeAndValidateChannel`; each room's own indexer is per account.

**Rules from the 2026-12-06 audit (fixed 2026-12-06, AUDIT_2026-12-06.md):**
- A multi-part photo or voice note is never cut in two in memory: the trim and the launch read keep a group whole
  (`cutKeepingPartGroups`, `fetchConversationWindows`); one still incomplete after a minute rewinds that chat's cursors once.
  A readable copy replaces a stored "[Encrypted message]" (`replaceUnreadableMessage`).
- Every `beginBackgroundTask` has an expiration handler and ends exactly once (iOS kills an app that overstays).
- A tap on a link in a chat, in text or a card, shows its choices; Posts' cards still open on a tap (`tapShowsChoices`).
- Gift requests are checked and sealed (`GiftRequestAsker.prepare`) before their screen closes; the waiting one is per
  account. Gift banners honor K's notification and sound switches (`GiftLinkWatch.banner`); a take-back this phone made is
  silent in the push; "Your gift has returned" only once the chain shows it.
- A push registration answered after Log Out or a switch is never applied (`accountEpoch`); unregister waits for it.
- Pending routes are cleared at Log Out (`PendingRoutes.clearForSignOut`). The open post's pinned copy wins while it's
  on a thread stack; pins go when it closes.
- A full indexer page that can't move its cursor grows the page, else the read is incomplete; an unreadable REST answer
  is a failed read, never "no history".

**Rules from the 2026-12-05 audit (fixed 2026-12-05, AUDIT_2026-12-05.md):**
- A node's submit answer counts only with this transaction's id; a request unanswered past its grace restarts the stream.
- Testnet gifts derive their own secret (`KaspaGiftLink.secretName`); mainnet's never changes. No gift goes to an address with history.
- Anything slow before rows are added re-checks the account (parts in 1:1, groups, rooms). Group sends shown go out in
  order (`waitForShownSends`); a message that wasn't sealed goes back to the composer.
- The push extension applies Who Can Message even with another account's lists; K writes them on a switch and on background.
- A chat with nothing on the Chatting Address (owner, 2026-12-05) has a slim banner under its header (`ChatFundingBanner`:
  Show QR, the Chatting Address's full-screen QR, and Buy Kaspa), never a card over the chat; every message stays in view
  and tappable, and only the composer waits for Kaspa. 1:1, groups and public chats.
- From K Android's, K Desktop's and the extension's audits (same day): a failed balance read never counts as "nothing funded" (Discover,
  Cold Storage's too); handshake aliases are checked and capped (16 per chat), a held group invite's roots too (8, 128 members);
  link previews refuse names resolving to private, local or CGNAT addresses, redirects included; gift and invite links are
  matched in any case; a tip goes only to the post's signed author (read from chain first); the Review shows a username only
  once it resolves to that address on chain, as "@name"; a ChangeNOW quote must match the typed amount, its answer the refund
  address and within 2% of the rate; Cold Storage change skips hidden and multisig records; a handed-out address's first payment
  rings (`noteFreshAddressesHandedOut`); an invite link waits only with 0.2 KAS on it and its spend is read up to 1,000 deep
  (`linkSpend`); one invite opens at a time (`openingLink`). Portfolio: change to your own addresses is never a sell, unpriced
  rows show "—" in the summary, CSVs carry Source Address and Source Transaction, the Wallet figure counts a transaction once.

**Rules from the 2026-12-04 audit (fixed 2026-12-04, AUDIT_2026-12-04.md):**
- A reply and an edit belong to the chat they were started in: `startReplyTo(_:in:)`, `reply(in:)`, `takeReply(in:)`, `editing(in:)`, groups by their id.
  A send carries a reply only when its composer passes `replyTo:`; never read `replyingTo` in a send. Anything slow before a send passes `owner:`.
- Waiting Period: cancelled and sent are `pending` until the accepted spend says which (`settle`), and a coin this phone didn't spend stays in `lookUp`
  until its spend is found, then `follow` walks the chain. Never clear either for a failed read. No address is handed out for a wait that couldn't be read.
- A gift ends on a quarter of an hour (whole hours only before the owner's 12:15 became 1:00, 2026-12-04) plus a few ms: 0 to 3 on the hour, 0 or 1 on
  the other quarters (`KaspaGiftSlots`), so the words alone find it; one given for a day at most ends on the minute (owner: 5, 15 and 30 Minutes), which the
  words look at 30 days back. It comes back by itself with K open (`wakeForNext`). Add to those, never drop one. Its calendar (`QuarterHourCalendar`) opens on today.
- `WaitingPeriodManager` and `KaspaGiftManager` are `reset()` on Log Out and Delete Account; a send on hold keeps its reminder through both Log Out and a switch.
  `BackgroundTaskManager` wakes K for a hold's end and nothing else.
- Multisig: `setOwn` changes whose key is yours (each branch has its own count); `imported` is cleared wherever the keys step makes the wallet.
- A history row's Add to Portfolio takes the row's own amount (`transactionActionsPanel`'s `row`), never the transaction read alone.
- Who is hidden in a room is in the App Group (`shared_room_hidden_v1`), and checked on every path that shows a message @'ing you.
- A symbol newer than iOS 16 goes through `SystemSymbol.name(_:else:)`. Web pages are read by `PageHead`, in one pass; no patterns over a page.

**Rules from the 2026-12-03 audit (fixed 2026-12-03, AUDIT_2026-12-03.md):**
- A chat is swapped for another in place (`ChatDetailView`, `.openChat`): what waits in the composer (tip, photo, edit,
  reply) and every sheet of the one before goes first, and a send captures its recipient before its first await
  (`let contact = contact`).
- Multisig: addresses are found by the chain's history (`readHistory`), not only coins held; own outputs of a request made
  elsewhere are refused past the 20 anyone's K looks (`checkReach`); a change number is used up by `keep`, not by a Review;
  "coins gone" on send asks whether this very transaction went out. A wallet's chat changes only by hand. Nothing in a message
  says which key is this person's (`rememberOwnKey` only after they confirmed or sent it), and who posted a key beats any `#K` line.
- What a multisig wallet sends outside itself is a receive to your other addresses (`isOwnTransfer`): its signers are other people.
- A route from a notification or a link closes the Posts screens over the tabs first (`closePostsScreens`) and isn't a second
  tap on the dock (`show(_:asTap:)`). `KaPostsDockRouter.selectedTab` starts from the new tabs' own.
- One account switch at a time; Log Out writes dirty chats first; the first sync stops when its account is left. A limit on a
  wait is never a task group around `await task.value` (it waits for both).
- Push registration: at most 256 chats, group ids and aliases, the most recent, and K's own pick of 200 Received KAS addresses;
  a failed one backs off.
- Rooms: hidden senders are left out in the fetch, messages go in before a page's edits (`editsWaitingForTarget`).
- Portfolio and the Wallet card show "—" without a price, never $0.00 or a loss, and no percentage from nothing.
- **One chat per address** (TestFlight launch crash, 2026-12-03): chats are found by address as well as contact id
  (`getConversation`; a `Contact` made for someone who isn't saved has an id of its own), and a saved list with someone in it
  twice is merged (`oneChatPerAddress`). Never build a lookup from saved or fetched lists with `Dictionary(uniqueKeysWithValues:)`:
  one duplicate stops K, at every launch when it's saved. Use `uniquingKeysWith`.

**Rules from the third 2026-12-01 audit (fixed 2026-12-01, AUDIT_2026-12-01-3.md):**
- A send's change slot is claimed through `claimFreshChangeSlot(owner:)`, the owner captured
  before the first await; an account switch refuses the send. `replaceSpendingAddress` keeps a
  name or kUSDT address shown, re-reads the old address's coins, and hides it as waiting, so Kaspa
  landing there later brings it back.
- The one-time address tidy runs only on a complete names read (`readOwnersOfNames`).
- Group read markers are block times; late messages under them count (`groupLateUnread`), as
  rooms' `lateUnreadByChannel`. Group catch-up checks `walletGeneration` after every await.
- A pending chat opens only when `pendingChatCanOpen` (Chats on screen or settled), on every path.
- A payment filed from the mempool copy is re-checked for 20 minutes and removed only when REST
  says not accepted and the mempool no longer holds it.
- ChangeNOW creates carry `changeNowSession`; a finished swap stores ChangeNOW's actual amounts.
  Portfolio's Import Address skips swaps a portfolio already holds. A maybe-sent kUSDT trade goes
  in its own account's bell (`TrestlyTrade.recordMaybeSent`).
- The username fee rebuild is adopted only once the chain copy has caught up to its tip
  (`FeeRebuild`); a failed one waits 6 hours.
- The indexer health probe falls back from `/metrics` to `/stats` and `/broadcast-channels`
  (`probeIndexer`).

**Rules from the second 2026-12-01 audit (fixed 2026-12-01, AUDIT_2026-12-01-2.md):**
- Swap: errors show on the step that runs the swap (`SwapFailureNote`), the toast and
  `swapScreenClosed()` sit on the NavigationStack (and the Swap / Buy sheets), and Swap and the
  card buy can't be swiped away mid-flow (`interactiveDismissDisabled`). A maybe-sent kUSDT trade
  goes in the bell whatever screen is left. A sale's source is captured when the exchange is made.
- Portfolio: a swap is in a portfolio under `changenow:<id>` or its Kaspa txids (Trestly's id,
  `kasSendTxId`); every Add to Portfolio checks both ways (`SwapService.isInPortfolio`).
- Receive (`ReceiveSwitcherSheet`): with no spending keys, only the Chatting Address. The fresh
  address is resolved once per sheet and revealed only after 1 s on screen or a copy. One screen
  when it fits, else it scrolls (QR at least 160 pt).
- Tips From follows a quantum source's change slot (`KaPostsTipSourceStore.followChange`). Only money sends mark
  an unknown outcome (`submitTransaction(marksUnknownOutcome:)`). Max leads with that coin. A
  quantum send counts coinbase coins left behind.
- Scheduled posts: a lost cancel answer is checked against the indexer, and a post the indexer
  cancelled that K didn't ask to is signed again (`rescheduleAfterLostCancel`) only when K's own
  edit lost its answer. A refused edit
  keeps its text in Drafts. The edit margin uses the indexer's clock when it's ahead. Posts
  start only while K is active; a share to Posts is hidden with Posts off.
- The node subscription carries a generation that `unsubscribe` bumps; health checks give up when
  the primary changed under them; a live move always stops block-added on the old connection.
- Kasshi's X closes the no-Hub cover; the bottom Close strip hides with the keyboard.
- Usernames: reminders are planned across the phone's accounts (each name's last call and expiry
  first); fee totals rebuild once from genesis on Wi-Fi when a trimmed copy lacks them; registry
  errors read as a few translated sentences (`KachatNames.Failure`). Explorer links wait while
  any game board or the arcade composer is up (`GameCoverPresence.set(_:up:holding:)`).
- A name saved for someone met in a room keeps them a stranger to the push extension
  (`isAutoAdded`), by design (M6). The pending push queue is cleared only on Log Out.

**Rules from the 2026-12-01 audit (fixed 2026-12-01, AUDIT_2026-12-01.md):**
- A KAS send with an unknown outcome records its coins (`markUnknownOutcome`), and every hot-wallet
  selection leads with that coin (`KasiaTransactionBuilder.UnknownOutcomeCoins`), so a resend
  conflicts with the first and at most one lands.
- A hot-wallet quantum source spends every coin (up to the input cap; the Review names any left
  behind, and Coin Control is hidden), change to a fresh quantum slot; Compound of a quantum
  address goes to a fresh quantum slot. `sendFromSpendingAddress` refuses an account switch or a
  changed address (`expectedAddress`). Fresh quantum slots are re-checked after every await.
- Trestly trades refuse while a scheduled post holds a coin on the trading address
  (`TrestlyTrade.coinsClearOfK`; the pinned page's pending set can't be reached). A closed Swap
  ends its kUSDT trade's approval (`swapScreenClosed`, per-trade session). ChangeNOW payout and
  card-buy addresses are handed out (hidden-waiting) as soon as used. A site send with an unknown
  outcome closes with Done, never Try Again. Permit, Sign and Connect sheets arm after 800 ms.
- Pending push entries carry their account; a payment push counts only what the transaction pays
  this account. In-app banners name senders as the push does (`displayName`). The language picked
  in K reaches both extensions (`shared_app_language`); the share extension is translated.
- Posts notifications start on MainTabView's appear and stop on Log Out. Discovery has its own
  browsing pause reason. The subscription's standby is the best other node and stand-ins are
  never kept as standby; a closed gRPC stream fails its pending requests; moving to a better node
  subscribes there first and stops the old one without disconnecting it.
- .kachat reminders add 3 days and 1 day before expiry for names push doesn't cover, at most 48
  pending. Username fees keep untrimmed per-day totals (`RegistryState.feeDays`); unknown is "–".
  The Explorer's key tag says Couldn't Check when an input is unresolved, and is remembered per
  address. Explorer links wait while a game cover is up (`GameCoverPresence`).
- Errors reach the screen through `UserFacingError.message(for:)` (KasiaError sentences, NFC,
  Shortcuts translated); "Address #n" is localized; amounts use `KaspaUnit.plain`.

**Rules from the 2026-11-29 audit (K Desktop's and K Android's findings, AUDIT_2026-11-29.md):**
- A fresh regular address is never handed out twice: anything that shows one takes it through
  `holdFreshRegularIndex(for:)` (card buy, kUSDT Receive, Trestly, swap payout) and releases it if
  unused; waiting, handed-out and Receive-pointer slots are skipped (`isFreshIndexTaken`).
  Swap pays to exactly the address it previewed.
- An unknown balance is "--", never 0 or part of a sum, and is never cached as 0.
- Posts off cancels the undo countdowns and the outage probe; nothing asks the Posts indexer.
- Push pacing is per kind (`PushKindReliability`): rooms and groups slow down only while their own
  pushes arrive. A slow pass's turn counts only when it completes. A pushed room is read every
  beat until its message lands.
- Nothing marks a chat or group read while K isn't active.
- Portfolio entries carry their currency; totals never mix currencies. Fiat uses the currency's
  own decimals (`currencyMinorUnits`) and never shows "-0".
- Site signing refuses block / unblock and three-base64-field profile strings.

**Back from KaPay (phase 2, 2026-11-21):** Portfolio (`Views/Portfolio/`, kept on the phone) (an entry's transaction ID has a row of its own, never its note,
owner 2027-01-01: `PortfolioTransaction.transactionId`; what older builds wrote in the note is taken out as it's read, `noteWithoutTransactionId`) (owner, 2026-12-01: the last portfolio can be deleted too, leaving none; an empty saved list
is never seeded again, `PortfolioLedgerStore.hasSavedPortfolioList`, only a wallet that never had one
gets "Portfolio 1". With none, Portfolio's + first asks to Create a Portfolio, then opens its sheet,
and Add to Portfolio's first step creates one; a CSV import still makes one), Cold Storage (`Views/ColdStorage/`, KasSigner; Coin Control is KaPay's
`CoinControlView` there, showing spending and KasSigner coin labels), the full `.kachat` market (claim,
renew, list, buy, offers, reminders: `Views/Ecosystem/KachatMarketView.swift`,
`KachatNamesLiveViews.swift`, the `.kachat` tab, labeled Usernames, its Hub tile an "@" symbol and its header and title "Usernames" (owner, 2026-11-26; the ".kachat" wordmark, `KachatTabIcon`, is only the dock image now); Your Domains' .kachat card is KaPay's
`KachatLiveDomainsTab`; the .kachat tab's Your Names row, like For sale, shows only once the account owns a name). Usernames' top left
is a stats button (owner, 2026-12-01: `KachatFeeStatsView`, `KachatNamesRegistry.feeStats`): what
usernames have paid miners over the last 24 hours, the last 7 days, the last 30 days and all time, in KAS and your
currency. 24 hours, 7 days and all time come from the indexer's `/names/activity/stats` fees. 30 days uses
its `last30d` once served (INDEXER_HANDOFF.md); until then K adds up the registry prices of the
last 30 days' `/names/activity` events. With no indexer, all four come from the walked events'
prices, and Trestly trading (`TrestlyProvider` for Trestly's site inside K, `TrestlyConnectSheet` →
`TrestlyBrowserView`; Manage kUSDT's Open Trestly pill, on the Total Balance card beside Bridged by Trestly, opens the site (owner, 2026-12-01), and Send kUSDT's From step has Swap Stablecoins and, on mainnet, Buy kUSDT with Debit Card (owner, 2026-12-03) when no address holds any; Wallet's Swap trades kUSDT itself, see "Swap"). Each is a tab that starts in
Kaspa Hub (Portfolio is inside Wallet since 2026-12-02). The `.kachat` registry is KaPay's with KaChat's own parts merged back in (contact identity
lookups and the unnamed sweep, the chain copy walked off the main thread, the profile resolver's
cache, the names indexer setting); Edit KaChat Profile is KaChat's own
(`KachatProfileEditorView.swift`; its Save is at the top right, owner 2026-12-09). Usernames' search field searches as you type: its key is Done and a swipe down closes the keyboard (owner, 2026-12-09). The ported code's `WalletService` is `ChatService` here.
**Back from KaPost (phase 3, 2026-11-21):** KaPosts (`Views/KaPosts/`, the `.kaposts` tab:
`KaPostsPageView`; KaPost's settings are in Settings > Chats & Posts (`PostsSettingsSections`), its notifications are behind Profile's
bell, and your profile is the dock's Profile tab; Edit Profile's Username section (first, since 2026-11-23) has "Get a username", which opens the
.kachat tab;
tips go through `ChatService.sendPayment(tip:)`) and Public Chats (`Views/Chat/PublicChat*`,
`PublicChatService`, `PublicChatStore` in `KaChatBroadcasts-<hash>.sqlite`). **Room messages are kept for good, like posts** (owner,
2026-12-02; 30 days for indexer rooms and 3 for the rest before): nothing in a room is removed for its age, only the machinery
rooms are pruned, to 30 days (`pruneExpiredMessages`). Opening a room loads its last 30 days (`backfillWindowMillis`); Load
earlier messages pages older ones in from the indexer (`loadOlderMessages`, from `olderHistoryCursor`, not from the oldest row
held, so a gap is filled) until its first message. The indexer must stop deleting room messages after 30 days too
(INDEXER_HANDOFF.md); what it already deleted is gone. Room Info says Kept for: Forever. **For a room the indexer tracks, the indexer is
the truth** (owner, 2026-11-25: "work like KaPost", `dropRowsTheIndexerNoLongerHas`): what a read
returns is what the room shows, and a delivered message the phone holds in the span the read
answers for, that the read doesn't have, goes with its reactions and edits (a moderator's removal,
its sender's delete, anything the indexer no longer serves). The newest page answers from its
oldest row up to 90 seconds ago, so the newest message goes too (about 16 s with the room open, two
8 s polls; the sweep beat for a closed bell-on room; on opening otherwise); an older page answers
between its oldest row and `before`, a minute inside both. Never below the page's oldest row (an
indexer holding less than the phone says nothing about older messages), never the machinery rooms, an empty page or a failed read; only the app-wide indexer;
your own messages once 5 minutes old; a row goes on its second miss, or its first on the first
read after the room opens and in the Rooms list's check. That check
(`checkListedRoomsAgainstIndexer`, when the Rooms page shows) reads each indexed room nothing else
keeps current (bell off, not open) once, at most every 2 minutes, so previews are current too. No brake on how many go at
once: if the indexer loses history, phones show that too, as KaPost would. The cache stays for
drawing at once, the Chats list, outages and rooms with no indexer. **Delete for Everyone** (owner, 2026-11-25): your own delivered text message's
menu in a room, after a confirmation, sends `{"type":"delete","targetTxId":...}` in the room
(`MessageDeleteCodec`, `deletePublicChatMessage`); the message goes once the delete is sent, and
stays (edits and reactions too) if it isn't. A delete counts only from the target's sender, in that
room, never in the machinery rooms (chess, bots, arcade); applied from pages, sweeps and the block
stream (`applyIncomingDeletes`) and remembered per account as room|txid|sender
(`PublicChatStore.recordDelete`, `kachat_room_deletes_v2_<wallet>`, newest 2,000) so the message
can't come back; never a row, banner or push. The indexer removes the target (indexer repo
docs/ROOM_MESSAGE_DELETES.md). Room voice notes look like 1:1's (owner, 2026-11-25): the waveform, dragged to scrub, in
`PublicChatVoiceNoteBubble` for one part or many (a one-part note is a long note of one part;
length and waveform cached in `VoiceNoteInfoCache`). Room messages translate like KaPost posts:
a Translate link under someone else's message in another language (owner, 2026-11-24), and in its
long-press menu (`PostTranslationService`, served by the message indexer). Rows never detect a
language on the main thread: `canOfferWithoutWaiting` answers from the cache or detects off it and
bumps `detectionRevision` (a row input), so a fast fling doesn't stutter; a non-Latin script needs 2
letters, Latin 4 (so "大家好" offers Translate, 2026-11-28). Scrolling a room by hand cancels its
settle-at-the-newest (`OnUserScroll`). Public rooms are in the Chats
list with everything else, or alone with the filter on Public Chats (see "Everything is one list"). The dock's Chats
badge counts chats, groups and bots, not rooms (owner, 2026-11-25). **Public Chats starts empty** (owner, 2026-11-26: nothing
may feel added without the person's say): no room is joined for anyone, and once per account the
first launch of that build leaves every room K had added (default, language and indexer rooms,
switched-off ones) unless its bell was on or it was pinned (`clearAutoAddedRoomsOnceIfNeeded`,
`kachat_rooms_opt_in_v1_<wallet>`, after `silenceRoomsOnceIfNeeded`). With the filter on Public Chats the empty list says so, with
Add Public Chat. A room's row (`ChatListView`: Delete leaves any room, drops its pin; one the indexer
keeps leaves at once, one you made asks first; Mute, Pin, Mark as Read). The +'s Add Public Chat opens
**Add Public Chat** (`PublicRoomBrowserView` in `Views/Chat/PublicChatRoomViews.swift`): the featured rooms
and every room the indexer reports, each with Join (Open once joined), Other Languages on its own
screen, and Create at the top right, which first says how a room nobody indexes works
(`PublicRoomCreateInfoView`) and then takes its name. A shared room link asks before joining, the
default rooms too. The + has New Chat, New Group Chat and Add Public Chat
(2026-12-02; with the filter on Public Chats the + is Add Public Chat itself). There is no gear (Edit Default Public Chats is gone). The default rooms are
#kaspa and #report-bugs. #kachat-bugs is an ordinary indexer room again, under More Rooms (owner,
2026-11-25: it was retired for #report-bugs that morning, then brought back since the indexer still
tracks it); `PublicChatService.retiredChannels`, which moves accounts off a retired room and
redirects its name, is empty. The indexer must track `report-bugs` (INDEXER_HANDOFF.md). **Rooms added on the indexer** (owner, 2026-11-25): every room the app-wide
indexer's `GET /broadcast-channels` reports (its panel's `broadcast_channels`) is a default room
too (`PublicChatService.indexerDefaultChannels`, part of `curatedChannels`), with no app update:
offered in Add Public Chat, never joined for anyone. The machinery rooms
(`hiddenIndexerRooms`) and retired names are left out. K asks hourly, and within a minute when
Add Public Chat opens (`IndexerTrackedRooms.didChange` updates pushes and wording; it joins nothing).
A room the indexer drops stops being a default and leaves everyone's list (owner, 2026-11-26:
any room the indexer listed, even one you joined by name or posted in; nobody indexes it, so its
history and pushes would stop with no explanation), pin included, once it's been off the
indexer's list 2 hours (`droppedAutoRoomGrace`, two hourly reads). K remembers per account the
joined rooms the indexer listed (`kachat_rooms_indexer_listed_v1_<wallet>`, `noteIndexerListedRooms`;
one off the list and not joined is forgotten, so joining it again later keeps it). A room the
indexer never listed (your own, or one with its own indexer) stays. Switched off, it's left once missing 7 days (`droppedRoomGrace`, so one short
answer doesn't turn it back on). A room you join starts with its bell ON (owner, 2026-11-26:
you chose it; `joinChannel(notify:)`, machinery rooms stay silent); until then every room started
silenced, bell off (owner, 2026-11-24). The 2026-11-25 build silences every account's rooms
once, the first time its room store opens (`silenceRoomsOnceIfNeeded`,
`kachat_rooms_silenced_once_v1_<wallet>`), including the #kaspa and #kachat-bugs bells older builds
turned on; after that the bells are whatever the person picks, kept across updates. Rooms with their bell on add to the title's cycle button and the app icon, not the dock. KaPosts
is on the dock since 2026-12-03; both open from links and pushes
(`KaPostsRoutes` in MainTabView; `.kaPost` and `.publicChatRoom` links open in the app), and the push
registration sends their real fields again (PUSH_EXTENSIONS.md). The ported code calls the app
"KaChat" and the feed "KaPosts". Posts and room messages have Report (`ContentReport`, an email to
support).
**Back from KaPlay (phase 4, 2026-11-21):** Chess (`Views/Chess/`, `Views/Games/GamesView.swift`,
`ChessTournamentService`, `ChessTournamentEngine`, `ChessBotGame`, `ChessBotLeaderboardService`,
`ChessBotLinks`, `Utilities/ChessBotEngine.swift`): the `.games` tab, called Arcade (KaPlay until 2026-11-26; a card per game; Chess is online
1v1 and 8-player tournaments in the hidden `chess-arena` room, and five bots whose results are
stamped on chain in `chess-bots`), starting in Kaspa Hub. The leaderboards are on Arcade >
Chess's own screen (`ChessHomeView`'s 14-stop cycle button; owner's call, 2026-11-22: no longer a
Hub tile; the separate leaderboard screens were deleted 2026-11-24). KaPlay also has an arcade (owner, 2026-11-23, ARCADE.md): Snake, 2048 and Blocks,
native and seeded, so every game replays to its score (`ArcadeEngines.swift`); a finished game is
stamped in the hidden `#kplay-arcade` room (`ArcadeStampJob`), the boards come from the indexer's
`/arcade/leaderboard` (INDEXER_HANDOFF.md, open) with your own stamped best merged in
(`ArcadeLeaderboardService`), and Share to KaPost writes a `kachatarcade://` challenge, drawn as
`KaPostArcadeChallengeCard`, whose Play opens the game with the score to beat. Chess's screen is laid out like the arcade games' (2026-11-24, `ChessHomeView`): a Play card whose
Play opens a half sheet (1v1, Tournament, Bots), then the leaderboard, whose cycle button steps
through every board (1v1, Tournaments, each bot; each this month and all time). Every This Month /
All Time switch is KaPost's cycle button (`CycleCapsuleButton`; past six stops it shows "3/14", not
dots). 2048's icon is the number (`ArcadeGameIcon`). Every page switch inside a screen is that button too
(`PageCycleBar`, which replaced `UnderlineTabBar`: an address's History / UTXOs / Domains, Cold
Storage accounts, Swap; also 1v1 / Tournaments' pages and a profile's Posts / Replies). No
underline tabs. A score shows
"stamped" once the node takes the stamp (then checked on chain for 90 s, taken back if it never
lands). Share to KaPost stays in KaPlay (owner, 2026-11-24): KaPost's composer slides up over the
game (`KaPostQuickComposer`, posting at once, no undo window), Post sends it and the X closes it,
back to the game. The composer shows a challenge link (arcade or bot) as the card the feed will
draw, putting the link back on the end when posted. KaPlay's arena side is merged into `PublicChatService`: chess sends tied to
their account (`sendPublicChat(deferNoInputRetry:expectedSender:)`), own arena rows waiting for
the chain's time (`localStampSentAt`, dropped by `checkUnconfirmedServiceRows` at about 75 s), the
arena indexer's own health (`PublicChatIndexerClient.arenaHealth`, `ArenaIndexerHealth`,
`.arenaIndexerAvailabilityChanged`, never the message indexer's `.indexerAvailabilityChanged`),
repaging after a lapse or an outage, and `readArenaFromChain` while it's down. The arena follows the
message indexer (`AppSettings.publicChatIndexerURL`), so there is no Chess card in Connection
Settings. A KaPosts bot challenge card (`KaPostBotChallengeCard`) opens the bot in KaPlay
(`ChessBotLinks.open`, `.openGames`), and Share to KaPosts opens the KaPosts composer. The 1:1 chat's
Play Chess is unchanged; the arena shares its board pieces. Account removal clears bot records and
the arena's pending stamps. KaPlay's `kachatchess://` scheme is registered here too (owner's call, 2026-11-21: KaPlay is retired), so a challenge link tapped anywhere opens the bot in KaPlay (`ChessBotLinks.open`); while KaPlay is still installed, iOS picks either app.
**Leftovers from the retired apps (2026-11-21):** KaPost's Terms of Use (`Views/Onboarding/TermsOfUseView.swift`,
`KaChatTerms`): the first screen until agreed (`ContentView`, `kachat_terms_accepted_version`),
readable in Settings > Help & About; bump `currentVersion` when the text changes. Their URL schemes are
registered here (`kaposts`, `kapay`, `kachatwallet`, `kachatchess`): posts, rooms, profiles,
payment requests, `kaposts://compose?text=` (the KaPosts composer) and `kapay://market` (the
.kachat Marketplace) open in KaChat (`KaChatInternalLink`, `KaChatApp.handleIncomingURL`). The app
icon's badge is the Chats tab's count plus bell-on rooms plus KaPosts' unseen activity (`AppTabBadge.appIconCount`) (`ChatService.updateAppBadge`,
also run by `DockBadgeSync`). Both set it through `AppTabBadge.applyIconCount`, which skips only a
number this run already put there and forgets it whenever the app comes to the foreground; room
and KaPost pushes number the icon from the same shared count as chat pushes (2026-11-26: a read
room left "1" on the icon until the next open). Settings > Help & About has the Usernames Guide
(`KachatSetupGuideView`) and kUSDT Guide. The product was called KaPost
(singular; owner, 2026-11-21); since 2026-11-26 its screen, Hub tile and Settings row say Posts
(see Section names), and no string says KaPost since 5.6.1; code names (`.kaposts`, `KaPostsView`, `[KaPosts]` log
tags, the `kaposts` push thread) stay as they are.
**Back from before the split (phase 5, 2026-11-21):** Kaspa Websites (`.apps`, `ProfileAppsView` in
`Views/Ecosystem/KaspaWebsitesView.swift`, each site in `InAppBrowserScreen`), a tile in Kaspa Hub,
restored from git as it was when it left on 2026-10-24. KaChat Stats came back with it and left
again on 2026-11-25 (owner): the Explorer's K Activity card replaces it (its real numbers will come
from the same `GET /stats`, STATS_INDEXER.md); a saved Hub layout drops the gone tab by itself.
**K Explorer is the default explorer** (owner, 2026-11-26): Settings > Advanced > Kaspa Explorer lists K
Explorer first (`KaspaExplorer.k`), then kaspa.stream and explorer.kaspa.org. Every "View in
Explorer" link goes through `KaspaExplorer.txURL` / `addressURL`, which for K are
`kachat://explorer-tx/<id>` and `kachat://explorer-address/<address>` (`ExplorerDeepLink`): they
come back to `handleIncomingURL`, close any sheet, and open the Explorer on that page, on mainnet
and testnet. It's the default for new installs, and everyone was moved to it once
(`kExplorerDefaultMigration`, `kachat_k_explorer_default_migrated`); another pick sticks.
**Explorer (2026-11-25):** K's own block explorer, so nothing opens a website: the `.explorer`
tab in Kaspa Hub (`Views/Explorer/`). Data (owner: "wire it up to kaspa.stream"): kaspa.stream's
REST API (`ExplorerAPI`; api.kaspa.stream, api-tn10.kaspa.stream on testnet; the open-source
kaspa-rest-server api.kaspa.org also runs) for search, transactions, blocks, addresses (balance,
full paged history with Load More, .kachat name, kUSDT from Trestly) and the network numbers
(hashrate, reward and next drop, supply, price, fee estimate); new blocks and the newest
transactions live from K's own node (`ExplorerLive`: the block stream's `ExplorerBlockDetail`,
built only while the Explorer shows, client "explorer"), since that API has no live feed; a block
or transaction seconds old opens from the node's copy until kaspa.stream indexes it. Transactions
are labelled by what they are in K from their payload and covenants (`ExplorerAPI.classify`:
KaChat message, handshake, public chat, KaPost, .kachat, kUSDT, swap, chess, arcade...). Home:
search, the live DAA score, tiles (Hashrate, Mempool from the node, Network Fee, Market Cap, Block
Reward, Top Addresses: owner 2026-12-14, KAS Price's tile gone, the 1,000 addresses holding the most Kaspa from
kaspa.stream's `/addresses/top`, `ExplorerTopAddressesView`), supply, K Activity, then Blocks / Transactions / K Activity lists. Battery (audit
2026-11-25): the live card's block graph runs at 30 fps and pauses with the feed (hidden in the Hub,
not active); blocks are converted and classified off the main thread, by payload prefix only
(KaPost signatures are checked only on a transaction's own page); the feed resets on a network
switch. A transaction whose inputs aren't known (node-sourced) shows "–", never an amount with
change in it; an address's own history shows that address's net (+ / -). Address pages load 20,
then 40 per Load More. Unaccepted mining rewards are left out of address histories entirely (owner, 2026-11-25); any
other transaction the network didn't accept
(`ExplorerTransaction.isAccepted`, from kaspa.stream's `is_accepted`; above all the coinbase copies
every block merging a found block carries) reads Not Accepted, dimmed with its amount struck
through, and doesn't count in an address's Received / Sent. Address
pages carry a small tag under the address saying whether it shows its public key (`ExplorerKeyExposureTag`, owner 2026-11-30, a tag, no explanation): a regular (P2PK) address is Public Key Exposed from the start; a script-hash one is Quantum Resistant until it has sent something out (any input spending from it, found by walking its history, up to 25 more pages, else Couldn't Check), then Public Key Exposed. A contract whose script checks no signature (the invite pot: no key exists) stays Quantum Resistant when spent (owner, 2026-12-09, `revealsKey`, read from the spend's signature script). Address
pages cycle History and Assets (Kaspa and kUSDT, kUSDT shown at 0 too; the Coins page was removed,
owner 2026-11-25). A dollar value is the Explorer's price, else the app's saved one (`KasPriceModel`), "–" with neither, never $0.00 (`ExplorerFormat.usd`: an address opened from a link before the Explorer home ran read $0.00). Hashrate, KAS Price,
Block Reward, Market Cap and Network Fee open a full chart (`ExplorerChartView`: 24 Hours / 7 Days
/ 30 Days / All Time, drag to read a point, high / low / average): hashrate is kaspa.stream's
history (with the Mining Estimate calculator under it, moved from Portfolio, whose hashrate card
and screen are gone, owner 2026-11-25), price Portfolio's feed (CoinGecko, then Gate.io), market cap
that price times the supply then, block reward the emission schedule. Search works as you type
(`liveResults`): a .kachat username shows its address, an address (found anywhere in pasted text,
checked with `KaspaAddress.isValid`) its name and balance, a 64-character id whether it's a
transaction (with its K kind) or a block, asked only on Search or a tap (it could be a pasted
private key; this wallet's own keys are refused, audit 2026-11-27 L5); tap the row to open it. From K's indexer (`ExplorerKStats`): the K Activity card
reads `/stats` (24 Hours, 7 Days, All Time by protocol; no 30 Days, owner 2026-11-25) and leaves off
what isn't served; the richer `/stats/activity?period=` (the window before, the bars) is asked for
in INDEXER_HANDOFF.md (indexer docs/EXPLORER_STATS.md) and read as soon as it's served. **The
indexer only counts K's own transactions** (owner, 2026-11-25: it tracks only what nobody else
serves): network fees come from Kaspalytics (`ExplorerKStats.loadKaspalytics`, its undocumented
`/api/charts/transactions/accepted/fees/total` and `/average`, daily since 2023-10, mainnet only,
fetched hourly). The Network Fee tile is yesterday's average fee per transaction, in KAS (never
sompi, owner); the fees chart is 7 Days / 30 Days (daily totals) and All Time (monthly), credited
"Data: Kaspalytics"; demo, and saying so, only when Kaspalytics doesn't answer. Explorer strings are English until the owner
settles the design.
Staying out (owner's call, 2026-11-21: not now): the home-screen widget, Simple Mode and calls
(calls left on 2026-11-11: no CallKit, PushKit, WebRTC or Nextcloud Talk, other clients' `call_*`
messages are dropped, `CallSignal` in Models.swift). Don't restore them unless the owner asks.

## Build Commands

Important, never build yourself, always ask user to build.

```bash
# Open project in Xcode
open K.xcodeproj

# Build from command line
xcodebuild -project K.xcodeproj -scheme K -destination 'platform=iOS Simulator,name=iPhone 17' build

# Tests: no command runs them. KaChatTests/ isn't in any target and the scheme's TestAction is
# empty, so `xcodebuild ... test` has nothing to run.

# Clean build
xcodebuild -project K.xcodeproj -scheme K clean
```

## Architecture

### MVVM Pattern with Singleton Services

The app uses MVVM architecture with global singleton services injected via SwiftUI's `@EnvironmentObject`:

- **Entry Point**: `KaChatApp.swift` initializes all services as `@StateObject` and injects them into the view hierarchy
- **Services**: Singleton pattern (`*.shared`) for core business logic, all marked `@MainActor` for thread safety
- **ViewModels**: `@ObservableObject` classes that bridge services and views
- **Views**: Pure SwiftUI views organized by feature (Chat, Contacts, Onboarding, Settings)

### Key Services

| Service | Purpose |
|---------|---------|
| `WalletManager` | Wallet lifecycle, key derivation, balance tracking |
| `ChatService` | Message polling, conversation state, sync with indexer |
| `NodePoolService` | Main entry point for gRPC node pool (POOLS_v2 architecture) |
| `NodeRegistry` | Persistent node storage with health/profile tracking |
| `NodeSelector` | Capability-aware node selection with scoring |
| `NodeProfiler` | Node discovery, DNS resolution, health probing |
| `GRPCConnectionPool` | Manages gRPC connections with circuit breakers |
| `UtxoSubscriptionManager` | UTXO subscriptions with failover and keepalive |
| `KasiaAPIClient` | REST HTTP client for Kasia Indexer |
| `KeychainService` | Device-specific Secure Enclave credential storage |
| `MessageStore` | Core Data message persistence, device-local, one SQLite store per wallet |
| `ContactsManager` | Chat contacts (per wallet): names, deletion tombstones. KaChat no longer reads or writes the phone's Contacts (removed 2026-10-08; no `NSContactsUsageDescription`) |
| `AddressBookManager` | Contacts, called the Address Book in code (opened from Chats' top left, `AddressBookView.swift`; shown as "Contacts" since 2026-10-28, "Addresses" before): saved Kaspa addresses with a name and note, per wallet, on device only (the Nextcloud `kachat-contacts.json` sync left in 5.6). A saved name is the display-name fallback after a name you gave the chat. An entry's picture is a photo you assign (files in Application Support/AddressBookPhotos/<wallet hash>/, `photo` in the backup, size and removal in Settings > Storage) or else exactly the avatar the address set on its own profile (`AddressBookAvatar`, never the chat contact's backup photo); an assigned photo also wins everywhere else that address's avatar shows, chats included (`KNSAvatarView`). Import / export (Contact Actions): a JSON file via Files. It replaced phone-Contacts sync, which wrote Kaspa addresses into people's iCloud/Google contacts |
| `KasiaTransactionBuilder` | Constructs signed Kaspa transactions |
| `KachatNamesService` | `.kachat` names. **Live on both networks**: testnet-10, and **mainnet since 2026-10-09** ("mainnet v1", kachat-domains docs/MAINNET.md: registry `348bd2c8…75a4`, the audited v4 contracts with yearly periods, 90-day grace, 30-day renewal window, register 4000/2000/1000/250/35 KAS). `isLaunched` is true on both; `networkName` / `addressPrefix` pick the network's bundled manifest (`Resources/kachat-names-<network>.json`), pins and price tables (per network in `KachatNames.Manifest`), address prefix and cache folder, and a network switch resets the manifest and registry. Mainnet opened to everyone in the app on Friday 2026-10-16 8:00 AM Eastern; the countdown that gated it until then was removed (audit XP-028). **Before any registry switch on mainnet**, build the old-registry offer clean-up first: the app only reads its manifest's registry, so offers on the old one vanish and stay locked (audit IOS-066, left as is; KACHAT_NAMES.md warning at the top). **Address profiles are not registry data** (`profilesEnabled`, every network since 2026-10-05): a `kchat:1:profile:` self-send from the chatting address (`KachatNamesActions.profileSigner()`), so "Edit KaChat Profile" saves on mainnet too (primary name greyed out there), and mainnet identities are profile-only (`GET /profiles/{address}`; the indexer side is kachat-indexer `docs/KACHAT_PROFILES.md`). Any UI change must work on both networks. It loads and verifies the registry manifest (registry v4 or v5, `registryVersion`: fixed price tables baked into the gap and name, one genesis whose covenant-id binding is verified; v5 adds `import` from a migration snapshot of the previous registry). The name template hash and the price tables are pinned in the app (`Manifest.pinnedTemplateHashes` by version, `pinnedRegisterPrices` / `pinnedRenewPrices`), the v4 gap too; the offer and the v5 gap per deployment in `Manifest.deployedTemplateHashes`; an indexer-served manifest is accepted only when every template hash is pinned. The bundled `Resources/kachat-names-testnet-10.json` is the live testnet-10 v5 registry on the audited contracts since 2026-10-09 (audit C2): genesis `b6223f0f…e24f`, registry `1283f749…bfa2`, imported from the drill registry `fdc403f5…571d` (6 names; 24-hour periods, 6-hour grace, 2-hour renewal window). Register, renew, list, buy and offers are back in KaChat since 2026-11-21 (from KaPay: `KachatNamesActions`, `KachatNamesBuilder`); name transactions ask Face ID (`SwipeUpToSendScrollView.authReason`) |
| `KachatNamesRegistry` | `.kachat` reads (lookup, by owner, a buyer's offers, identity) from the names indexer when `GET /names/status` matches the manifest's registry covenant id and the indexer is at most ~1 minute (600 DAA) behind the network - re-checked on every refresh - else from its own chain walker: the registry's live UTXOs kept from genesis, spends found via the REST API's `/addresses/{p2sh}/full-transactions`, decoded and verified against output scripts (`KachatNamesRegistryState.swift`, pure, tested by `scripts/test_kachat_names_registry.swift`) |
| `KachatNamesActions` | The `.kachat` actions (the full market is back since 2026-11-21, from KaPay: register, renew, list, buy, offers, with `KachatNamesBuilder`): also `saveProfile` and `profileFee` (the `kchat:1:profile:` record), `ownNamesAndOffers` (this wallet's names across its keys), `ownNameKeys`, `marketAddresses` and `follow(txId:)`, which watches the mempool, then the REST API, so the receipt shows Sent / In a block / Updated in K. Screens in `KaChat/Views/Ecosystem/KachatNamesLiveViews.swift` |

### Messaging Protocol

1. **Handshake**: Initial key exchange, stored in sender's self-stash on-chain
2. **Contextual Messages**: Encrypted messages using shared secret derived from handshake
3. **Payments**: On-chain KAS transfers with optional encrypted metadata
4. **Audio**: Voice messages encoded with the Opus codec (vendored `Opus.xcframework` via `OpusBridge`). On chain, 16 kbps CBR in 60 ms frames (`VoiceNotePolicy`): 1:1 up to 2:50 as tagged parts of at most 14.5 s, groups up to 1:50 as tagged parts of at most 9.8 s, each limit set by 1 KAS of total fees; shown as one bubble. Group voice is sealed as the binary media frame inside the unchanged `gcomm` payload (older and other clients can't read group voice notes until updated). See MESSAGING.md "Long voice notes (multi-part)"

### Network Communication

- **Kaspa Node (gRPC)**: Managed by `NodePoolService` (`NodePool/*`) for UTXO subscriptions, transaction submission, and peer discovery
- **Kaspa Node (wRPC over wss)**, the second transport (owner, 2026-11-25): the same node RPC in
  wRPC's JSON encoding over a WebSocket (`NodePool/WRPCTransport.swift`). `GRPCStreamConnection`
  opens a `WRPCSocket` instead of a gRPC stream for a `ws://` / `wss://` `Endpoint`
  (`transport: .wrpcJSON`, with its `path`; its key is the whole URL) and turns every request and
  answer into the protobuf messages gRPC would carry, so the pool, subscriptions, sends and
  failover don't know which transport they use. gRPC stays the default. A `wss://` node can be
  pinned in Connection Settings > Node (the Welcome Guide has no node step since 2026-11-26). **Public fallback**
  (`NodePoolService.evaluatePublicFallback`, `PublicNodeFallback.swift`): on the default node or
  Automatic Scan, when no gRPC node has answered for 30 s while one was tried (DPI, firewalls
  that refuse HTTP/2, the pinned node down), up to two public nodes from the Kaspa resolvers
  (`*.kaspa.stream/red/green/blue`, the list Trestly's node code uses) join the pool as
  `.publicFallback` records: ranked below every gRPC node, never saved, dropped once a gRPC node
  answers again. Never when the user pinned a node of their own ("Connected only to this node").
  Connection Status shows the protocol (wss) and a note while it's in use. **Automatic Scan finds
  wss nodes too** (owner, 2026-11-25, for restricted regions): with every DNS seed refresh it keeps
  up to three public wss nodes from the same resolvers as `.seed` records (`NodeProfiler.refreshWssSeeds`),
  dials new ones at once and saves them like any node, so a launch where gRPC is blocked connects
  through a known wss node in about a second. **Idle connections**: the subscription's primary
  is pinged every 15 s (60 s on cellular or Low Data Mode, on `ForegroundBeat`; skipped when a notification
  arrived within that time); the standby gets a GetInfo every 60 s (`pingStandbyIfDue`), since a
  proxy such as Cloudflare closes a connection idle for about 100 s. wss nodes rank below gRPC
  (`NodeRecord.rankingLatencyMs`, a NodeSelector penalty), so they win only when gRPC fails.
  Public stand-ins that haven't answered in 60 s are replaced, they leave only after gRPC has been
  subscribed and healthy for 2 minutes, wss seeds with no answer in 24 h are pruned, and resolver
  walks back off from 60 s to 15 minutes. Debug builds launched
  with `KACHAT_BLOCK_GRPC=1` (or `KACHAT_BLOCK_GRPC_SECONDS=N`, gRPC back after N s) can't reach
  gRPC, to exercise it (`DebugGRPCBlock`). Wire format notes are at the top of WRPCTransport.swift
- **Kaspa REST API**: Configurable via Settings (default: `api.kaspa.org` mainnet / `api-tn10.kaspa.org` testnet - testnet means testnet-10, where the covenants and the node pool's testnet seeds are; the retired TN11 default migrates forward) for fetching transaction history, payments, and UTXO fallback
- **Kasia Indexer (REST)**: Configurable via Settings (default: `indexer.kachat.app`; testnet has no default) for message indexing and retrieval

### Connection Settings

Settings > Connection Status (a row with the dot on its icon, opening a page) shows Node Status and, below it,
Indexer Status (owner, 2026-11-24): Connected, Degraded (a request failed within the last two
minutes) or Disconnected (`KasiaAPIClient.isIndexerDown`), from
`KasiaAPIClient.connectionState()`, with one `/metrics` request when the screen opens. DPI has
its own row and no longer makes the indexer read Degraded (2026-11-26). DPI is suspected only
when a request fails, fails again on a fresh connection, and HTTP/1.1 then works (one dropped
connection after the phone woke used to flag it on good Wi-Fi). HTTP/1.1 is not kept for the
whole network epoch: HTTP/2 is probed again after 5 minutes (15, then 30 if DPI keeps coming
back; `DpiModeState.claimHTTP2Probe`), and a working probe clears "Suspected".

Network endpoints are in Settings > Advanced > Connection Settings: a card per connection (Indexer, Node, Domains, Explorer, Trestly), each opening its own screen with Save (Node saves as you pick), as KaPay has it. All configurable:
- **Network**: mainnet / testnet toggle
- **Node** on testnet-10 (owner, 2026-12-14): `wss://alpha-10.kaspa.stream/kaspa/testnet-10/wrpc/json` by default
  (`AppSettings.defaultNodeAddress(for:)`, set once for a testnet profile kept from when it scanned). On mainnet: **Node**: pinned out of the box to `grpcs://node.kaspium.io`, Kaspium's own default (`AppSettings.defaultTrustedNodeAddress`, since 2026-11-21; settings still on the retired `toccata.kaspium.io` move to it as they decode). Use Default resets to it. A node is `host:port`, `grpcs://host` or a wRPC `wss://host/path` (a resolver's `/wrpc/borsh` path is taken as its `/wrpc/json` sibling)
- **Indexer URL**: Kasia message indexer endpoint
- **KaChat Names Indexer URL** (Domains tab, `AppSettings.kachatNamesIndexerURL`): where `.kachat` names and profiles are read. Separate from the message indexer so a user can run their own names indexer; same KaChat indexer by default (`indexer.kachat.app`, `AppSettings.defaultIndexerURL`; saved `kachat.duckdns.org` defaults migrate forward as settings decode; testnet has no default indexer, so its chat, push and names fields start blank and the retired `tnkachat.duckdns.org` is cleared), and settings saved before it existed copy the message indexer. Falls back to the chain walker when it can't serve the registry.
- **Kaspa REST API URL**: Block explorer API for transaction lookups
- **Trestly API URL** (Trestly card, `AppSettings.trestlyAPIURL`, kept per network in `ConnectionProfile`): where kUSDT balances are looked up (`GET /tokens?owner=`). Blank means the network's default (api.trestly.io / testnet.trestly.io). **Trestly Site URL** on the same card (`AppSettings.trestlySiteURL`): Trestly's site (its `/terms` is the Swap agreement's link).

Settings are stored in `AppSettings` struct with network-specific defaults and loaded via `AppSettings.load()` static method (safe to call from any context).

### Name services: .kachat only

Since 2026-11-23 (owner's call) K reads no other Kaspa name service: KNS (.kas), dotk (.k) and
Kaspa Names (.kaspa) are gone, `KNSService` with them. Typed names resolve as `.kachat` only
(`NameServicesClient.resolveEverywhere`, one answer; no "Other domains"); Your Domains, Manage
Addresses, Cold Storage and an address's Domains tab show `.kachat`
names only; Connection Settings > Domains has only the KaChat Names Indexer URL. A contact named
after a `.kas` domain is still un-named on load (`ContactsManager.clearKasDomainAliases`), KNS
commit/reveal transactions are still kept out of chats as payments
(`handleKNSOperationTransactionIfNeeded`, no "domain transferred" message), and old "Sent/Received
.kas domain" chat lines still draw. A KNS commit whose reveal failed before then still holds coins
only its saved redeem script can spend: `KNSRevealRecovery` (`Services/KNSRevealRecovery.swift`,
with the reveal builder in KaChatTransactionBuilder) finishes those reveals on app-active and
wallet load, returning the coins; it starts nothing new (audit 2026-11-24 #4). Remove it a few
releases after no `kachat_spending_kns_reveals_` record is left. `KNSAvatarView.swift` is the app's shared picture code
(avatars, banners, the image cache), not KNS. A .kachat name is never shown with its ending
(owner, 2026-11-26: the Show .kachat Endings switch is gone; `KachatNameLabel.display` returns the
bare name): screens, the marketplace, Set as Name, and @mentions in rooms and KaPost posts draw
"@alice" whatever the sender typed. A copied name and text you send keep working with either form.

### Data Sync Strategy

The app uses a subscription-based approach to minimize polling:

1. **Initial Sync**: Full fetch of historical data on startup/wallet import
2. **gRPC Subscriptions**: Subscribe to `utxosChanged` for real-time payment notifications
3. **Fallback Polling**: If subscription fails, fall back to periodic polling until reconnected
4. **Adaptive per-object cursors** for handshakes/contextual messages:
   - Store `lastFetchedBlockTime` per sync object (handshake in/out, contextual alias in/out)
   - If last fetched block is within 10 minutes of current sync: rewind cursor by 10 minutes for reorg safety
   - If last fetched block is older than 10 minutes: use `lastFetchedBlockTime + 1` to avoid repeatedly downloading the same old window
   - Keep `lastPollTime` as a global fallback for first-time objects and migration safety

5. **A failed read never counts as read.** When a read keeps failing, even with its page size stepped down to 1, its phase is skipped: the cursors stay put and `lastPollTime` doesn't advance, so a later sync re-reads the window. A full sync that fails retries itself while the app is open (`noteFullSyncFinished`: 30s doubling to 10 minutes). `MessageStore.markSyncTrouble` only adds a note to the wipe-and-resync sheet, and the next complete sync clears it. Nobody should need to wipe to repair sync

Payment detection logic:
- **Incoming**: Our address appears in outputs but NOT in inputs
- **Outgoing**: Our address appears in inputs (we're the sender)
- Amount for incoming = sum of outputs to our address
- Amount for outgoing = output amount to recipient (non-change output)

### Live Message Delivery (1:1 chats)

Four independent, idempotent paths surface an incoming 1:1 message; all insert through
`ChatService.addMessageToConversation`, which dedupes by `txId` at both the fetch and the
conversation level, so overlap is harmless:

1. **gRPC `utxosChanged` subscription** (`UtxoSubscriptionManager`) on own + contacts' addresses.
   This is server-side state on the gRPC stream and dies with it. `GRPCStreamConnection` bumps
   `connectionGeneration` on every connect; the manager records the generation at subscribe time
   and re-sends `notifyUtxosChangedRequest` when it moved (15s health check +
   `verifyPrimarySubscription()` right after foreground reconnect), then posts
   `.rpcSubscriptionsRestored` so `ChatService` runs a catch-up sync for the dead window.
2. **Open-chat poll** (`startActiveChatPoll`) for the conversation on screen only: every 2 s while the subscription
   is down or for a minute after anything in the chat moved (opening it, a send, a message in), else 8 s, 24 s on an
   expensive path (owner, 2026-12-21). It checks the chat in memory each second, so activity brings the fast pace back at once.
3. **Foreground contact sweep** (`startForegroundContactSweep`): runs only while the UTXO
   subscription is down or not verified alive within 45s (`isUtxoSubscriptionHealthy`), 30s
   between sequential sweeps (60s on cellular, backs off to 120s on indexer errors), 120ms
   between contacts, a window of 12 per pass: the 4 most recent contacts every pass plus a
   rotating slice of the rest. Starts on app-active / wallet load, stops on background /
   wallet switch / logout. Its loop also carries the group catch-up ride-along.
4. **Remote push** (`PushNotificationManager`) and the **60s fallback poll**
   (`startFallbackPolling`), which runs only when the subscription is down and push is off.

**With the indexer down** (`KasiaAPIClient.isIndexerDown`: three failures in a row at least five seconds apart, so one timeout or network handoff changes nothing; one cheap request a minute checks whether it's back, and on recovery the sync cursors rewind to the outage so the indexer serves that window again): path 1 needs no indexer, since the payload comes from the node's mempool or the Kaspa REST API. History reads (handshakes, messages by sender and alias, payments, self-stash) answer from the address's history on the Kaspa REST API in the indexer's own shapes (`fromIndexerOrChain`), because a node keeps no history by address. Groups go to the block stream, on cellular too, and catch up from each member's history (`catchUpGroupsFromChain`). First-contact messages come from the block stream (`refreshInboxBlockScan`), since only the indexer can look an inbox tag up. Push can't work without it: that's server-side, so nothing arrives while the app is closed.

There is NO per-contact "realtime disabled" flag, spam detector, or per-contact 60s poll in the
code (`realtimeUpdatesDisabled`, `noisyContactWarning`, `recordIrrelevantTxNotification` do not
exist on any platform). Earlier docs described that feature; it was never built.

### gRPC Node Pool (POOLS_v2)

The app uses a sophisticated gRPC-based node pool architecture (see `POOLS_v2.md` for full design):

**Node Discovery (`NodeProfiler`):**
- Resolves DNS seeds using `getaddrinfo()` for all A records
- Discovers peers via `getPeerAddresses` from active nodes
- Filters by an allowlist of gRPC ports (15110/15111/16110/16111 mainnet family, 15210/15211/16210/16211 testnet family; see `NodeProfiler.allowedGrpcPorts`)

**Dynamic Probe Modes:**
- **Aggressive mode**: Fast probing (10s loop, 4min candidate interval) when pool is building
- **Conservative mode**: Slow probing (60s loop, 60min candidate interval) when pool is healthy
- Triggers conservative when: 5+ active nodes AND at least one with latency <200ms

**Discovery Pause:**
- Pauses discovery and candidate probing when pool is healthy enough:
  - 5+ nodes with latency ≤200ms, OR
  - 15+ total active nodes
- Resumes automatically when criteria no longer met

**UTXO Subscriptions (`UtxoSubscriptionManager`):**
- Sticky primary + warm standby pattern
- Keepalive ping (`getInfoRequest`) on the subscription channel: 15 s, 60 s on the foreground beat on an expensive path
- **Block-added is stopped on the wire** (`notifyStop`, audit 2026-11-25) when the last client
  (groups, rooms, the inbox scan, KaPost's fallback, the Explorer) leaves, and while the app is in
  the background; `ScannedBlock` is built only while a handler listens. Before, a node kept
  streaming every full block (~10/s) after the Explorer or a scan was done
- **Background** (`NodePoolService.enterBackground` / `enterForeground` from KaChatApp's scene
  phase): discovery and probing pause (a reason set, so MainTabView's own pause doesn't undo it),
  block-added stops, and in push mode the idle connections close
- **Pinned node** (the default): only the maintenance loop runs (no probe or discovery loops, no
  DNS or wss seed lookups); the keepalive is the health signal. Offline, the loops wait for the
  network (`NetworkEpochMonitor.waitUntilOnline`); a new network epoch only on a change of status,
  primary interface or expensive/constrained, and the primary is pinged before any resubscribe
- The registry is saved to Application Support/NodePool/records-<network>.json (`FileNodeStore`,
  at most 60 s after a change), not UserDefaults
- Automatic failover with state resync via `GetUtxosByAddresses`
- Triggers catch-up sync on restart/reconnect unless remote push channel is currently marked reliable (then debounced)

**Robustness:**
- **Network Epochs**: Health stats reset on network path changes (WiFi↔cellular, VPN)
- **Circuit Breakers**: Per-connection failure tracking with automatic recovery
- **Hedged Requests**: Race primary + backup for user-facing operations
- **REST Fallback**: `getUtxosByAddresses()` falls back to REST API when gRPC unavailable

### Push Notifications (Implemented)

Remote push notifications are implemented for background/terminated delivery. `PushNotificationManager` manages token lifecycle and indexer registration; `KaChatNotificationService` decrypts notification payloads when available.

**Key Points:**
- Requires fork of `kasia-indexer` with `PushNotificationActor`
- Devices register watched addresses (contacts) with indexer
- Push includes encrypted payload (≤3.5KB) for immediate decryption, or txId-only for large messages
- iOS Notification Service Extension (`KaChatNotificationService`) decrypts and displays actual message content
- App Group (`group.com.kachat.app`) shares keys/contacts between main app and extension
- Push reliability is scored by txId correlation between UTXO-notified incoming messages and APNs receipt:
  - 3 consecutive misses (after 60s grace each) -> `unreliable`, force re-register + immediate catch-up sync
  - First matched hit -> `reliable` again
  - When `reliable`, app-active/restart catch-up syncs are debounced (10 minutes)

### Data Storage

- **Keychain + Secure Enclave**: Seed phrases and private keys wrapped with device-specific SE keys (see Multi-Device section)
- **Core Data (local only)**: Messages in a plain `NSPersistentContainer`, one SQLite store per wallet. No iCloud/CloudKit anywhere in the app. Messages and groups come back to any device from the chain with the seed
- **UserDefaults**: Settings, contact aliases (fallback for wallet)

### Multi-Device Architecture

A seed can be entered on several devices; each keeps its own local message store and gets messages and groups back from the chain with the seed. Nothing else carries them (K's own Nextcloud left in 5.6). The app never uses iCloud or CloudKit - removed in 4.1 - so there is no iCloud container entitlement and nothing about a wallet reaches Apple.

**Bundle Identifiers:**
- Bundle ID: `com.kachat.app`
- App Group: `group.com.kachat.app`
- Keychain Access Group: `$(AppIdentifierPrefix)com.kachat.app`

**Device-Specific Secure Enclave Storage (`KeychainService`):**

Seed phrases and private keys are encrypted using the device's Secure Enclave, making them non-transferable between devices:

```swift
// Device ID derived from SE public key hash (first 8 bytes)
let seKey = try secureEnclavePrivateKey()
let publicKeyData = SecKeyCopyExternalRepresentation(publicKey)
let deviceId = SHA256.hash(data: publicKeyData).prefix(8).hexString  // e.g., "a1b2c3d4e5f6g7h8"

// Keychain keys are device-specific
"kachat_seed_phrase.a1b2c3d4e5f60718"  // Device 1
"kachat_seed_phrase.29e8f7a6b5c4d3e2"  // Device 2
```

- Each device must enter the seed phrase separately during setup
- SE-wrapped data cannot be decrypted on other devices

**Per-Wallet Stores (`MessageStore`):**

Messages are partitioned by wallet address using separate SQLite files:

```swift
// SQLite file per wallet, suffix = SHA256(walletAddress).prefix(8) hex
"KasiaMessages-a1b2c3d4.sqlite"  // Wallet 1
"KasiaMessages-e5f6g7h8.sqlite"  // Wallet 2
```

- Switching wallets reloads the appropriate message store
- All Core Data queries filter by `walletAddress` field
- Persistent history tracking stays enabled on the store (Core Data refuses to open a store that had it and lost it); `purgeOldHistory()` trims it on every load

## Code Organization

```
KaChat/
├── App/              # KaChatApp, ContentView (router), LaunchRouter, MainTabView
├── Models/           # Models.swift (core)
├── ViewModels/       # SettingsViewModel
├── Views/            # SwiftUI views by feature: Chat/, Chess/, ColdStorage/, Contacts/, Ecosystem/
│                     # (Kaspa Hub, .kachat, bots, Edit KaChat Profile), Explorer/, Games/, KaPosts/,
│                     # Onboarding/, Portfolio/, Settings/, Shared/, Tokens/
├── Services/         # Core business logic, API clients, crypto utilities (+ NodePool/)
├── Shortcuts/        # App Intents / Shortcuts integration
├── Generated/        # Generated protobuf/gRPC sources
└── Utilities/        # CryptoUtils, KasiaCipher (ECIES, in KaChatCipher.swift), Bech32, ...
```

Companion targets at the repo root: `KaChatNotificationService/` (push decryption extension) and `KaChatShareExtension/` (share sheet).

## Key Dependencies

- **P256K** (swift-secp256k1, SPM): secp256k1 elliptic curve library for key derivation and signing
- **grpc-swift + SwiftProtobuf** (SPM): gRPC stack for the node pool (`KaChat/Generated/*` holds the generated protobuf/gRPC sources, regenerated from rusty-kaspa's protos by `scripts/regenerate_protowire.sh`)
- **Opus** (`external/opus/Opus.xcframework`, vendored): audio codec for voice messages, linked through the Objective-C bridge `OpusBridge.h/m`

## Patterns to Follow

- Mark all service classes and view models with `@MainActor` for UI thread safety
- Use async/await for all asynchronous operations
- Error handling via `KasiaError` enum with `LocalizedError` conformance
- Kaspa addresses use Bech32 encoding with `kaspa:` or `kaspatest:` prefix
- Amounts are in sompi (1 KAS = 100,000,000 sompi)

## UI Patterns

### Chat Composer (ChatDetailView / GroupChatDetailView)

The input bubble is the text field only. Everything else is in the "+", which opens the
action button's panel above it, in 1:1 and groups (owner, 2026-12-03; a half sheet of tiles before): tap, or hold and slide to a
choice. `panelMenuPress` + `PanelMenuOverlay` with one `PanelMenu` (the title menus' too); the keyboard goes down first and the
panel follows its button, its rows closing up when there are too many for the screen. Play Chess' time controls take the rows' place in the same
panel, under "Play Chess", which goes back (owner, 2026-12-03: `FloatingActionMenu.Item.next`). What another choice asks next
(which dollars) comes up in the same panel too (owner, 2026-12-05; a half sheet before):

- **1:1 order:** Send (owner, 2026-12-08: the Kaspa and kUSDT logos together, `FloatingActionMenu.Item.showsAssetLogos`; it asks next, in the panel, Kaspa (the chat's Send KAS steps), each dollar token with its balance (kUSDT, `dollarItems`; Send Dollars was its own row until 2026-12-08) or Kaspa Gift; a bot's chat has Send Kaspa alone). All three open their steps under the composer, keyboard-sized (owner, 2026-12-08): kUSDT's (`TokenSendView(chatStage:)`) end with its Review building the transfer into a card in the message bubble (`stagedToken`), sent by the Send arrow, anything typed following as a message; the gift's (`WithdrawKaspaView(inlineChat:)`, a tap to send in place of the swipe) end with its link put in the message field to send here. A Message Requests chat keeps their full sheets. Camera, Photo, GIF, Voice Message, Play Chess, and Send Handshake where needed (only where first contact still needs one).
- **No Tip and no Request Payment there** (owner, 2026-12-04: redundant). Tips are on posts and profiles, set in Settings > Chats & Posts > Tipping; a payment request is made in Wallet >
  Transact and its link pasted in a chat.
- **Sending dollars** (2026-11-20; under Send since 2026-12-08): Send's next step lists the dollar tokens (`dollarItems`, every
  `isDollarStable` token: kUSDT today, so other stablecoins join the list later), then `TokenSendView`
  with the chat as the recipient (`init(token:chatRecipient:name:)`): no To step, From with a "To
  <name>" chip, How much, the review and swipe up, like the chat's Send KAS sheet. It sends to the
  contact's chatting address; then `ChatService.recordTokenPayment` adds the "Sent 12.50 kUSDT" bubble
  and sends a `token_payment_notice`, which the contact's app checks on chain before showing
  "Received" (MESSAGING.md, "Token Payments in a Chat"). No memo.
- **Groups:** Camera, Photo, GIF, Voice Message. A group has no single recipient for pay or chess.
- **GIF** (since 2026-11-18) opens Photos showing only animated images and always goes on chain:
  Send asks GIF Quality (the photo tiers), `GIFPrep` re-encodes it to fit, and it goes as an
  `image/gif` photo (MESSAGING.md, "GIFs"). Bubbles and full screen play it
  (`AnimatedImageView`, one frame decoded at a time). No GIF search: GIPHY and Klipy forbid
  storing their GIFs, which on chain is permanent (owner's call: Photos only for now).
- **Media goes on chain** (K's own Nextcloud left in 5.6; no videos or files):
  - On chain: compressed photos and voice notes, both in the binary media frame (MESSAGING.md;
    in groups too, inside the `gcomm` payload). An on-chain photo asks High, Medium or
    Low as soon as it's picked (owner, 2026-12-08), then waits in the bubble with two pills over it: its quality (tap to
    pick again, `photoQualityPill`) and its fee (tap: the Network Fee panel's speeds and Edit, every transaction paying its
    own fee times the speed, `sendImage(feeScale:)`); Send sends it as they say. A photo's and a voice note's fee pill
    shows whatever Show Fee Estimate says. Public chats have the panel and voice speeds too (`PublicChatChannelView.feePanel`,
    `sendPublicChatVoiceParts(feeScale:)`), and Posts' composer's Est. fee line opens it when shown (`postFeePanel`; the speed
    rides with the post's text, `KaPostFeeChoice`, read by `submitPayloadTx`; not for edits or scheduled posts). Group chats work the same way (`GroupChatDetailView.feePanel`,
    `sendGroupImage(feeScale:)`, `sendGroupVoiceNoteParts(feeScale:)`, each part priced from its own sealed payload)
    (`PhotoQualitySheet`; `PhotoTier`: up to 1, 0.5 or 0.1 KAS, which is 368 / 184 / 36 KB in
    1:1 and 243 / 121.5 / 23.5 KB in groups). A photo bigger than one transaction goes as
    `mediaPart`-tagged chunks shown as one bubble once all are in ("Photos: quality tiers and
    multi-part photos" in MESSAGING.md). There is no Higher quality photos setting any more.
    Voice is 16 kbps CBR Opus in 60 ms
    frames, as long as 1 KAS of fees allows (`VoiceNotePolicy`): a 1:1 note runs up to 2:50 in
    parts of at most 14.5 s / 31 KB (0.977 KAS at the max), a group note up to 1:50 in parts of
    at most 9.8 s / 21 KB (0.964 KAS). The chat shows them as one bubble with gapless playback,
    and they count as one unread and one notification ("Long voice notes (multi-part)" in
    MESSAGING.md). Older and other clients can't read group voice notes until they're updated.
    Recording works the same in both composers: the button beside the bar stops the recording
    (as does the length limit), it encodes ("Encoding…"), then "Audio ready" with a play / pause
    preview of the note as it will be sent, and the button sends it; the trash throws it away
    at any stage (`ChatDetailView` audio mode, `VoiceNoteRecorder` in groups).
  - Camera and microphone access (`MediaAccess`, `Views/Shared/CameraCaptureView.swift`): the
    composers ask the first time, and once access is off show `mediaAccessAlert` (Camera / Microphone
    Access Required, Open Settings, Not Now) instead of a blank camera or a bare error. The
    permission prompts' reasons are in Info.plist, translated in each `<lang>.lproj/InfoPlist.strings`.
  - The message fee pill (text only; voice notes and photos price their own parts and can't be
    tapped) opens the Network Fee panel under the composer, as a staged payment's does (owner, 2026-12-08: Normal, Fast 2x,
    Priority 5x of the estimate, Edit on the slim keypad; `messageFeeStep`). A voice note ready to send opens it too, for a fee
    market: every part pays its own fee times the speed (`voiceFeeScale`, `sendVoiceNoteParts(feeScale:)`; Edit's total is
    spread the same way). The pill is capped by `MessageFeeLimit` (KaChatTransactionBuilder.swift): above 1 KAS the editor
    refuses, above 0.01 KAS it asks "Use a High Fee?", and the builder clamps a custom fee between
    the network minimum and the cap. Messages don't ask for Face ID, so this is their guard.
  - Drafts are per account (`kachat_message_drafts_<address>`) and are cleared on Log Out and
    Delete Account, along with every delivered notification. Quick reply needs the phone unlocked.
  - Paste, drop and share-extension photos go on chain. Pasted, dropped and share-extension
    photos opened in the composer ask for a quality too. A photo the share extension sends
    straight away has no sheet to ask, so it goes at Low.
- **Paying in a 1:1 chat** (owner, 2026-12-08): Send > Kaspa opens the Send KAS steps under the composer, keyboard-sized
  (From, then Amount; Cancel and Continue under the keypad). The Amount step's Review puts the payment in the composer as a
  card inside the message field's bubble, over the text (`paymentStaged`, `stagedPaymentCard`): what's typed with it is its memo (at most 140 characters), its fee is the
  pill above the field (tap: the speeds and Edit in the panel, `paymentFeeOptionsStep`), a tap on the card opens UTXO
  Selection in the panel (`CoinControlView(onClose:)`), its X drops it, and the Send arrow sends it (no swipe). A gift
  request's chat (Message Requests, no composer) still ends on the Review below.
- **Paying (the Review):** Send Kaspa (and `startInPaymentMode`) opens the Send KAS steps, not a composer
  mode: the Send Kaspa steps from Amount (the keypad, KAS or fiat, Max) to the Review, which holds
  the encrypted memo (the payment payload's note, ≤140 chars, shown in the bubble), and
  `SwipeUpToSendScrollView` (swipe up to send; an amount under the dust limit is warned about on
  the Review, not asked again). See "Send Kaspa screens". The memo
  is sealed to the recipient, and the seed reads it back on another device (see
  "Reading back what you sent").
- **After paying:** the swipe-up screen shows Sent with the transaction until Done (a deferred
  payment just closes the sheet). Tapping a payment bubble (sent or received) opens its
  details in the app's pop-up: amount, memo, time, View in Explorer (the Settings explorer) and Copy
  Transaction ID. A payment that isn't on chain yet says so instead.

### Sending and receiving a message (2026-12-04)

Your own message flies in as iMessage's do, in every chat: private, group, public, bots and a chess game's (owner: "very beautiful").
As in the owner's recording of iMessage (2026-12-05): the text field turns into the bubble, field-wide, the moment Send is tapped, narrows to its side, then rises.
One piece, `Views/Shared/SendFlight.swift`: the bubble lifts out of the text field where it was typed and flies to its place on a spring,
the list moves up with it frame by frame, and the row's name, time and picture fade in as it lands. A photo, voice note or payment rises from
just above the composer instead. For a new chat screen:
- its rows have `.sentFlight(id:time:isOutgoing:arrivals:)`, its bubbles `messageActions` (or `.flies()`), and its own-message scroll goes through
  `SendFlight.shared.land { its usual scroll }`;
- `SendFlight.shared.expect()` right before the composer is emptied for a send, never for an edit;
- the service adds the pending row without `withAnimation`, whose fade would hide the bubble.
- the row goes in within the tap itself, and the screen rebuilds its list right there (`showMessage` / `showGroupMessage` / `showPublicChat`, then
  `sendShown…` in a Task): anything awaited, read back or signed first shows as lag (owner, 2026-12-04: tap to takeoff 220 ms, now 75).

One that comes in grows out of its bottom left corner as the list rises to it, only with that chat open and in front, at its newest message; more
than three at once (catching up) just appear. The screen has a `ChatArrivals`, shows it the end of its list right before its rows (`arrivals.see`),
and when `arrivals.hasNew` its scroll goes through `SendFlight.shared.arrive { its usual scroll }`.

Reduce Motion keeps the plain scroll. Debug builds launched with `KACHAT_FAKE_SENDS=1` show texts as sent and send nothing, and a made-up answer
comes in two seconds later, to look at both.
**Nothing else runs while something is on its way** (owner, 2026-12-04: "as smooth as possible"): badges, saving, the push service's lists and rooms' summaries
wait for `SendFlight.shared.rest()`; do the same with any new work a message sets off. Bubbles are `Equatable` in all three kinds of chat: a value a
bubble shows has to be in its `==`. The Chats list under a chat is frozen (`CoveredListFreeze`) and catches up a second after things are quiet. What's
only for the list isn't on `ChatService`, which redraws the open chat (`ChatFetchStates`). Photos and voice notes leave the composer as they show
(`onShown`), not once sent, and are decoded before that (`MediaFile.prime`, `VoiceNoteInfoCache.prime`), remembered by content: the id changes when sent.
`KACHAT_FAKE_SENDS=2` does everything a send does but submit, to see it with the phone as busy as it really is; what it shows as sent stays in the chats.

### Smooth scrolling (2026-11-24)

The feed, the Chats list and chat history redraw rows many times a second while they scroll, so
nothing in a row's body may scan a whole post or message, read UserDefaults or the App Group, hash
files or decode images. Remember results instead: `ArcadeChallenge` / `KaPlayBotChallenge` check
for their scheme in place before matching, the group row's preview and group bubbles' text are
memoized per message (keys: the content's stamp, `KachatNamesRegistry.identityRevision` and
`GroupDisplayNamesRevision`, so edits and renames show), Message Requests' count is memoized in
ChatService (`requestCountMemo`), KaPost tips are held in memory (`KaPostTipLedger.tipsCache`;
`record` re-reads the App Group, which the extension also writes), assigned photos are cached by
address and decoded once, avatar links are parsed once (`avatarSource`), `AppSettings.activeNetwork`
reads the network without copying the settings, and `WhoCanMessage.current` is cached (`DefaultsBackedCache`). A post's action row is built once and
lays itself out in one pass (`KaPostActionRowLayout`: 18, 12 or 8 pt gaps, whichever fits; not
ViewThatFits). The Chats list rebuilds coalesced (180 ms, never held past a second) and only writes
a changed list.
The 2026-11-25 sweep: names and pictures redraw through `IdentityChangeTicker` (KNSAvatarView.swift:
the registry, social pictures and Address Book merged into one publish per quarter second), which
`KNSAvatarView` and KaPostsView observe instead of the stores; KaPost's two hidden feeds don't redraw
(`KaPostsHiddenFreeze`); a post's link checks (`textParts`), styled link text in chat bubbles,
group @mention text, room @username scans (`UsernameMention.tokens`) and long voice notes' and
multi-part photos' decoded parts (`PartsInputMemo`) are cached; a photo bubble shows a decoded
thumbnail on its first frame (`cachedThumbnail`) and only a GIF's bytes are read to animate it.
The 2026-11-27 smoothness audit (AUDIT_SMOOTHNESS_2026-11-27.md):
- Chats: list rows are value rows (`ConversationRowContent`, `.equatable()`, observing nothing),
  `allEntries` is memoized and the list watches `IdentityChangeTicker`. `identitiesChanged` pings
  ContactsManager and AddressBookManager once per burst, a second in. Back from a chat, the trim
  and refresh wait 0.45 s, and Private / Public Chats fade (`.id(listFilter)`). `PayloadSniff` skips
  every chess and reply decode whose bytes can't match. A far jump to the newest lands near the
  bottom first (`landNearBottomIfFar`). Room rows take their translation state as values.
- Posts: Following and Feed/Popular each keep their own posts, paging and pill (`stashedFeeds`,
  `switchFeedSource`); back within 5 minutes only asks for newer posts. Cells listen only to their
  own translation key (`translationSeen`). The thread's reply text lives in
  `KaPostThreadReplyBar`. Opening a post takes a snapshot view, the full picture only for the menu
  (`capture(withPicture:)`). The bell's store saves within a second, and on background and an
  account switch.
- Lists: `OwnAddressList` is lazy with a flat fill; Manage Addresses and Cold Storage batch their
  Used answers and debounce reloads; back within 2 minutes Cold Storage reloads balances only. The
  Explorer home doesn't observe `ExplorerLive` (`ExplorerStatsObserver`, `ExplorerFeedObserver`;
  no DAA in `ExplorerNetworkStats`), and a chart drag lives in its own object
  (`ExplorerChartSelection`, `PortfolioChartScrub`).
- Screens: the dock's icons are cached (`DockDotIcon`; the Hub menu and `HubMenuState` are gone since 2026-12-10). Step flows call
  `stepSlide.begin()` in `go(to:)` and put `.ignoresKeyboardWhileSliding(stepSlide)` on the step
  stack, so Continue never rides the keyboard while sliding. The App struct observes only
  WalletManager and SettingsViewModel.
Opening a post uses the cover's own id on its first frame (it flashed "This post could not be
loaded"); the post a screen opens on is pinned in `chainResolvedPosts` (`pinOpenedPost`): the feed's reload as the Posts
tab came up dropped it, and a notification's first tap read "could not be loaded" (2026-12-06); the slide's picture beneath is a full-resolution `snapshotView`; a swipe back that
closes the post is never put back on screen (the pop check waits 0.15 s); a list's pan waits for
the edge swipe to fail.

### @mentions (2026-11-24)

You can @ someone in group chats, public chats and KaPost only if they have a .kachat username
(`MentionsFeature.enabled`, `UsernameMention` and `MentionSuggestionList` in
Views/Shared/UsernameMentions.swift). Typing "@" suggests usernames: group members, a room's recent
senders and your contacts, plus a looked-up name for 2+ letters (rooms, KaPost). Groups send
`@<address>` (`GroupMentionCodec`, unchanged wire format; `encodeMentions` matches "@alice" and
"@alice.kachat") and show the member's name; the push extension shows those as names too
(`mentionsAsNames`), and "Only Notify if I'm Mentioned" works again. Rooms and KaPost send plain
`@username`: room bubbles style and link each one (`UsernameMention.attributed`, tap opens the
profile) and outline a message that @'s you; KaPost signs the mentioned keys
(`mentionedPubkeys`), which drives its "mentioned you" notification. KaPost's suggestions follow
the caret, not the end of the text (`KaPostsMentionToken.token(in:selection:)`, owner 2026-11-30),
so editing a post or typing mid-post offers names; an edit opens with the caret at the end. Room mention pushes for
bell-off rooms are an indexer handoff (INDEXER_HANDOFF.md).

### Notification switches (audit 2026-11-24)

Every switch must hold on every path: the app's own banners (`InAppBanner`, the KaPost poll),
`willPresent`, the push extension (it reads only the App Group, so each switch it needs is copied
there: `shared_notifications_enabled`, the sound and vibration, `shared_kaposts_notify_kinds`, the
group silent / mentions-only sets, contacts' modes, and `shared_room_bells_v1`, each account's
bell-on rooms, written by `PublicChatService.refreshChannels`), and the push registration (each
switch the server knows is in `buildWatchedSignature`, so a change re-sends it: rooms, KaPost kinds
with mentions, `notify_sound`, silenced groups, quiet members). The extension passes every push
through `applyingDeviceSettings` (master off silences, Play sound off drops the sound). A room push
with `mention: true` passes a room's bell. 1:1 chats and groups have a bell at the top right of the
thread (Silence / Unsilence, the same switch as the Chats list's swipe); a room's bell is in the
room. Registration needs no chat: the primary address alone (.kachat) or the Received KAS
addresses are enough.

### Settings

Eight rows, most used first (owner, 2026-12-02; fourteen, alphabetical, before; Connection Status since 2027-01-01). A new option goes on one
of these pages, not in a row of its own on Settings:
- **Account** (`accountPage`): Account Name, Back Up Account, Extended Public Key, Security's biometric switches, Delete Account last.
  Extended Public Key (owner, 2026-12-15, `AccountKpubView`, `WalletManager.accountKpub`): the account's kpub as a QR with Copy
  kpub, no text (as Cold Storage), behind the seed's biometric gate, to watch it in another wallet. Two pages: Chatting Address
  (m/44'/111111'/0', standard-path accounts only) and Other Addresses (m/44'/111111'/1', Manage Addresses' regular ones); never
  quantum ones. Each is checked before it shows: its addresses must be the account's own. The parent fingerprint uses `RIPEMD160`
  (scripts/test_ripemd160.swift).
- **Notifications** (`NotificationsHubPage`): one page, no sub-pages: the master switch, Show in Notifications, sound and vibration, Wallet, Posts.
  **Show in Notifications** (owner, 2026-12-19, `NotificationPrivacy`, shared by the app and the push extension, App Group
  `shared_notification_preview`): Name and Message, **Name Only** (the default: the title and a group's or room's sender stay,
  the body is "New message" or "New notification") or Nothing ("K", "New message", no sender picture). Every notification passes
  it: the extension's one `contentHandler`, `InAppBanner.post`, and every local notification K adds (`NotificationPrivacy.inApp`).
  A new one goes through it too.
- **Chats & Posts**: Who Can Message You?, Quick Reactions, Tipping, the cool down, Muted, Blocked.
- **Appearance**: Theme, Language, Currency, Show Fee Estimate, Show Profile Badge, Kaspa Hub.
- **Storage**: message retention, Cache & Photos, chat history export / import, Wipe and re-sync.
- **Advanced** (`AdvancedSettingsPage`; its string key is "Advanced Settings", "Advanced" alone being a skill level elsewhere):
  Connection Settings, Kaspa Explorer, Diagnostics, Testnet.
  Diagnostics' file is `K-diagnostics-<time>.zip` (owner, 2026-12-09; "kasia-diagnostics" before). iOS gives an app its system log for
  the running process only, so `CrashCapture` (AppLog.swift, started first in `KaChatApp.init`) keeps what a crash needs: every `AppLog`
  line in a log across launches (`log-history.txt`, 3 MB at most), a crash signal's or uncaught exception's stack with the binary's
  UUID and load address, and MetricKit's crash and hang reports (`crashes/`, the newest 20).
  The first crash it explained (build 96, 2026-12-09): Message Retention's batch delete on a launch iOS made in the background, phone locked;
  Core Data raised "never successfully opened the database", an exception Swift can't catch. Retention (both stores) now waits for K to be
  active (`AppActiveGate.whenActive`) and its delete runs inside `KCatchObjCException` (ObjCException.m). Store housekeeping that can wait
  should do the same.
- **Help & About**: the guides, then version, support and the legal pages.

There is no **Donate to K** in 5.5.1 or 5.6 (owner, 2026-12-15: App Review 3.1.1 holds that paying the developer needs In-App
Purchase), nor in 5.6 since main was merged in. It was under them since 2026-12-02: Send Kaspa filled in with @kdigitalfreedom's address.

The sign-in screen's App Settings (`AppSettingsView`) reuses Appearance, Security and Advanced.

### Long-press menus

A silenced chat, group or room shows a teal "Silenced" pill beside its name in the Chats list
(`SilencedPill` in ChatListView.swift, owner 2026-11-25), not a bell icon.

Chat, group, room and bot rows: swipe left for Delete, Silence and Pin (your own chat
has only Silence), right for Mark as Read or Unread, or hold for the same in a menu (a public chat's also has Share, which copies its invite link; owner, 2026-12-02: `RowHoldProbe`, a long
press on the row's cell). Rows and pinned circles feel like an app on the Home Screen (owner, 2026-12-02; a half sheet before): the circle
sinks (`HoldableCircle`, a UIKit view per circle for the touches), then lifts over the dimmed list with its menu growing out of it
(`ChatHold`, `ChatHoldOverlay`), the action button's own panel (`FloatingActionPanel`), never the system's glass menu; slide to
a choice and let go, or tap one.

**A held message** is the same (owner, 2026-12-03; a half sheet of tiles before): the bubble sinks, then lifts over the dimmed
chat with the action button's panel under it (it moves up, or shrinks, when there's no room; above the keyboard when that's up);
slide to a choice and let go, or tap one. One modifier for every bubble in private chats, groups, public chats and posts' link cards,
`messageActions(cornerRadius:)` (`Views/Shared/MessageHold.swift`): the copy is a snapshot drawn over the whole window, so a screen
needs no overlay. Pass the bubble's own corner radius. A link in a message's text, tapped or held, lifts it with Open Link, Copy Link and Reply; a tap never opens it by itself (owner, 2026-12-06), in private, group and public chats alike.

**No menu, choice or confirmation is a half sheet** (owner, 2026-12-05): each is the app's panel. One that grows
from a button is a `PanelMenu` (`panelMenuPress` or `PanelMenuDots`, drawn by `PanelMenuOverlay`); one with nothing to
grow from (a confirmation, a tapped avatar, a transaction row, a link) is `panelQuestion`, in the middle, Cancel last. A
post's panels are drawn over the window (`KaPostPanel`, `KaPostMenuDots`), as a cell sits on many screens. Half sheets are
only for content: forms, lists, details to read, QR codes, progress, receipts. Kept on purpose: Delete Account's warning
(full height, Back Up opens over it), the chess promotion picker (the pieces' drawings), the Buy flow's sheet.
A content sheet's rows are sized by measuring them: `fittedSheetDetent(estimate:)` (FittedSheet.swift) or
`fittedSheetDetents(_:)`, never a fixed `.presentationDetents([.height(…)])`; titles and explanations wrap in full.

### List titles and search

Contacts and Chats draw their title and search field themselves (`PinnedListHeader`,
`Views/Shared/ActionSheet.swift`) above the list, so neither scrolls away; Settings uses it for its
title alone. Not `.searchable` or a
large title: the large title collapsed into the bar on a scroll, where the balance took its place,
so the title could go missing. The bar stays `.inline` with a principal item, so it doesn't show
the title a second time.

### Creating an account, backups and Delete Account

These match KaPay (ported 2026-11-01); keep them matched with KaPay's copy.

Create New Account makes an account in one tap: 24 words, no passphrase, the next free default
name (`WalletManager.nextDefaultAccountName`: My Account, My Account 2 and on), once the kind of account is picked (see "Three kinds of
account"). Create with a Passphrase is the same choice, then `CreateWalletView` (also 24 words, through `PassphraseOptionView`, whose entry
screen shows the chatting address and its balance as you type).
Import still takes 12 or 24 words.

Creating never shows the seed phrase: an account made here is owed a backup
(`AccountBackupStatus`), and until the backup steps (`AccountBackupView`: why, get ready, the words
six at a time, a check of four random words, the passphrase and its check if there is one, where
to keep them) are finished, a pop-up asks each time K opens (`BackupReminderPresenter`, 2026-12-25; a strip on
Profile and a yellow dot before) and the Delete Account warning leads with Back Up Account; deleting is never blocked. The steps never offer a copy; Settings > Account > View 12 or 24 Words does
(a reveal lasts 20 seconds). Imported and older accounts are never owed one. Importing, by typing
the words or from a card, or finishing the steps starts a six-month timer; when it runs out the same pop-up asks (Check Now or Do Later), and
`BackupHygieneView` asks for five random words in random order on `SeedPhraseKeyboardView`, then
the passphrase if there is one. Passing, or Can't Complete This and the backup steps again, starts
the timer over; closing has it asked again at the next opening.

**SeedQR for KasSigner** (owner, 2026-12-15): View 12 or 24 Words, once revealed, has Show SeedQR for KasSigner
(`SeedQRView`): the words as a Standard SeedQR (four-digit word numbers, numeric mode, error correction L: a version 2 code
for 12 words, 3 for 24), which KasSigner loads from its home screen's scan. Never the Compact form for showing: KasSigner
can't load about one 24-word Compact code in 266,000. Blurred while recorded, hidden after a minute, never the passphrase.
Import's words screen has Scan beside Paste (`SeedQRScannerView`, on the multi-frame scanner's camera): a Standard SeedQR,
a CompactSeedQR or KasSigner's Plain Text QR, from its Seed Backup > QR Export. `SeedQR` is pure; check changes with
scripts/test_seedqr.swift (KasSigner's spec/vectors/v107/seedqr).
Timed Vaults' Recovery Phrase too: its making screen has Show SeedQR for KasSigner (its own warning), and Enter Your
Recovery Phrase has Scan beside Paste (12 words only), so the phrase can live on a KasSigner and come back by scan.

**NFC is out of 5.5.1 and 5.6** (owner, 2026-12-15, App Review 2.1 asked for a hardware video; 5.6 by merging main): NFCCard.swift,
NFCCardBackupView.swift and NFCCardRestoreView.swift (and RevealableSecureField.swift, which only they use) aren't in the app target's Sources, their two buttons are behind
`#if KACHAT_NFC` (never set), and the NFC entitlement, `NFCReaderUsageDescription` and the ISO 7816 identifiers are gone.
To bring it back: the four files into Sources, the flag (or the old `#if`), and those keys. What follows is how it works.

**NFC card backup** (`Services/NFCCard.swift`, in production builds since 2026-11-04;
`NFCCard.isAvailable` hides it where NFC can't read these cards, such as iPad): an extra copy of the words of a seed phrase the user
already has, on a Java Card loaded with [KaChat-NFC](https://github.com/KaspaSilver/KaChat-NFC) through
Kaspa Quick Start's NFC Card page. Not cold storage: the card never generates or uses a key. The
card commands and backup format are that repo's `docs/PROTOCOL.md`, shared across apps; change
them there first. Settings > Account > Back Up to NFC Card (`NFCCardBackupView`, behind the seed phrase's
biometric gate) only exists for an account with a BIP39 passphrase, because that passphrase is what
protects the account: it's never written to the card. The screen scans the card, takes a 6-digit
PIN, then saves and reads back. The PIN also derives the encryption key, so there's no separate
password. A forgotten PIN means reloading the card through Quick Start. The Import chooser's Restore from NFC Card (`NFCCardRestoreView`) reads with the PIN, asks
for the passphrase and checks it against the saved chatting address. It imports with the saved
name, family and chatting index, and like any import owes no backup. Saving to a card never clears
the backup warning, so the written phrase stays the main copy. The App ID needs Near Field Communication Tag
Reading on.

Settings > Account's last row is Delete Account (`DeleteAccountSheet`, the warning the sign-in screen's
Delete also shows; `WalletManager.deleteCurrentAccount`), and Log Out is the last row on Profile.
Deleting removes the account,
its messages, contacts and the bell's notifications from this device.

Incoming photos in a 1:1 chat have one rule and no setting (`ContactsManager.photosUnlockDate`):
until both sides have sent a message and 10 minutes have passed, each one waits behind a Tap to
View tile (`HeldPhotoTile`, owner 2026-11-26: it used to stay hidden with no way to see it early),
on-chain photos and Nextcloud photo links alike; after that they show by themselves. A tapped one
stays open while K runs (`HeldPhotoReveals`). While the app is open, every contact's profile is looked up again once an hour
(`ContactsManager.startProfileRescans`).

Switching accounts (owner, 2026-12-03): hold the dock's Profile, from any tab, and a panel of the accounts
saved on this phone rises over it (`AccountMenu`, `Views/Shared/AccountSwitcher.swift`; the hold is Kaspa Hub's,
`DockHoldRecognizer`, Profile's alone); slide to one and let go, or tap one. It was a button at Profile's top left and a half sheet. Picking one runs
`WalletManager.switchToSavedAccount`: Log Out, then sign in, the same steps as the sign-in screen;
an account whose keys aren't on the phone says so instead (`hasKeysOnThisPhone`). Add Another
Account logs out to the sign-in screen. The switcher and the sign-in screen's Saved Accounts show
each account's own picture (`SavedAccountAvatar`), saved on the phone by `DockAvatar` while that
account is signed in (`SavedAccountAvatars`, Application Support/AccountAvatars, by public key;
removed with the account), so nothing looks another address up.

A switch forgets the sync cursors, so signing back in re-reads every 1:1 chat from the start, and none of
that is new mail (2026-12-03: past messages came back unread). `rememberReadStateBeforeLeaving` saves how far the
account had been fetched (`kachat_history_read_through_<wallet>`), and `addMessageToConversation` counts nothing at or
before it (`historyFloorMs`). The saved read cursors load before any sync adds a message (`seedReadCursorsIfNeeded`),
since a store load keeps the larger unread count.

Message, group and room files open through `CoreDataStoreLoader`, which opens exactly the file it was
asked for: two overlapping opens (a switch) used to both open the newer account's file, and the second
failed with Cocoa 134081, "Storage problem", with nothing saved until a restart (2026-12-03). A file
already open counts as opened, and only the current account's file stays attached.

Every sign-in gets new tabs (`ContentView`'s `signInSession`, the `MainTabView` id, bumped on
sign-out), opening on Chats; without it SwiftUI brought the last account's tabs back, on Settings
and with no onAppear. Biometrics for account login are off by default.

### Face ID on deleting, not on sends

Sends don't ask for Face ID (owner's call, 2026-11-13): the swipe in `SwipeUpToSendScrollView` is the
confirmation, and a Siri or Shortcuts payment goes on its spoken Confirm, on an unlocked phone
(`.requiresAuthentication`). Messages don't ask either. `DeviceAuth` still guards both Delete Account
sheets, the keys-missing screen's Remove, .kachat name
transactions, the seed phrase and private keys. A device with no passcode can't do those
(`DeviceAuth` refuses and says why).

No privacy cover in the App Switcher (owner's call, 2026-11-15): the app's snapshot shows what was
on screen. Don't add it back, and audits shouldn't flag it. A cold launch
shows the K globe: Info.plist's `UILaunchScreen` (`KLogo` on `LaunchBackground`, black), then `LoadingView` draws the same
globe in the same place until the
account is loaded.

### Reading back what you sent

A seed reads back what it sent (since 2026-11-04), so history comes back on any device with no
extra transaction, fee or format change. `KasiaCipher.encrypt(senderPrivateKey:)` derives a
message's ephemeral key from the chatting key and the message's random nonce (HKDF,
`kachat-sent-message-v1`), and `decryptSent` works it out again to reach the shared secret. To the
recipient it's an ordinary message. Messages (`decryptSentMessage`) and payment memos
(`decryptSentPayment`) both do this. Whoever holds the seed can read these, which is the point.
Anything sent before this used a random key that's gone: it stays the hidden
`sentViaOtherDevicePlaceholder` unless an imported chat archive has its text. The full protocol note is
in MESSAGING.md; other clients need the same change for their sends to be recoverable.

### Send Kaspa screens

Every Send Kaspa screen is built from the shared pieces in `Views/Shared/SendKaspaComponents.swift`,
so they match: the 1:1 chat's Send KAS sheet, Send Kaspa (`WithdrawKaspaView`: Wallet's Send,
the Address Book, an address's Send, paying a payment request). Coin Control
(`CoinControlView`) lives there too. `SpendingAddressWithdrawView` is left for compounding one
spending address's coins: a review ("Consolidating X KAS", read-only) whose fee row's Edit swaps
in `SendFeeEditorScreen` in place (`editingFee`, `showFeeEditor(_:)`); the Max amount is worked
out again when the fee speed, a custom fee or the coins change. Amounts on the step screens are
`KaspaUnit.plain` (trailing zeros trimmed, "2.5 KAS"), never `%.8f`. The pieces and the step flow are KaPay's (KaChat Wallet's), ported
2026-10-28; keep them matched with KaPay's copy.

A send is steps, each sliding in (forward from the right, back from the left: a `Step` enum and
`go(to:)`), each drawing its own header (`SendStepHeader`) with the navigation bar hidden:
1. **To**: `SendStepScreen` + `SendStepQuestion` ("Who are you sending to?") + `SendRecipientCard`
   (`focusOnAppear`; Paste, Scan QR and Addresses pills under the field). On this first step the
   header has only the title and Cancel sits at the bottom beside Continue (`SendContinueButton`);
   later steps have Back and Cancel in the header.
   Send Kaspa's To also has Your Other Addresses (owner, 2026-12-17, `ownChoices`): a dropdown of the account's addresses holding Kaspa, then
   Fresh Address, a quantum one reserved for this (`freshSelfSendAddress`, given again until a send uses it).
2. **From**: "Where are you sending from?". On Send Kaspa it's one list of the addresses holding Kaspa, no pills (owner, 2026-12-17:
   `OwnAddressList(isOneList:)`): tick one, or several (`allowsSeveral`: "Multi Send" below). Nothing is ticked to start with, as a
   second tap would spend from both and link them, and a quantum-protected address being paid isn't in the list (it can't pay itself); a gift, a payment request and a fixed recipient take one, the Chatting Address
   picked. The chat's Send KAS and tips send from one address only, on purpose (owner, 2026-12-17: they go to one person; several at once is for managing your own addresses), and keep the Chatting Address and Choose an Address pills, whose list goes back to the pill when
   the Chatting Address is picked from it. The screen loads the From balance itself (`.task(id: source)`).
3. **Amount**: `KaspaKeypadAmountEntry`, the app's own number pad (`KaspaKeypad`,
   `KeypadAmountText`: 1-9, the locale's decimal point, 0, delete - hold to clear; at most 8
   decimals in KAS, 2 in your currency), so no system keyboard comes up. Above it a "To" chip and
   a "From" chip. The KAS / currency switch and Max stay; the footnote says Available, red when
   the amount is more than the From address holds. Continue reads "Review".
4. **Review**: `SwipeUpToSendScrollView` with `onBack`: "You're sending" with its value in your
   currency, a To / From / Total (amount + fee) card, then `SendFeeControls`. The To and From rows show
   each address in full (owner, 2026-12-01: `SendReviewAddress`, wrapped at any character with
   zero-width spaces so iOS never hyphenates it; display only, never copied), both drawn by
   `SendReviewParty` on every send's Review (Send Kaspa, the chat's Send KAS, a tip, both Cold
   Storage Reviews, Send kUSDT), inside the summary card above Total: the picture (44 pt) on the
   left, then the To / From label, the name and the full address, left-aligned (owner, 2026-12-01:
   kept over a titled-card version tried the same day). To's name is the one typed or known, else its username;
   From's is your username for that address when it has one, else "Chatting Address", the
   address's name or "Cold Storage". Total and the rest stay on the right. Only the fee speed,
   Coin Control and the fee's Edit can change; a Max amount is worked out again when they or From
   change. Starting the swipe dismisses any keyboard (`dismissSystemKeyboard()`).
5. **Fee editor**: the fee row's Edit (`onEditFee`) opens `SendFeeEditorScreen`: the whole fee on
   the keypad, "The network needs at least X KAS. A lower fee is raised to that.", an orange
   warning above ten times the minimum; Cancel and Confirm at the bottom, Confirm back to the review.

Where the steps start:
- `WithdrawKaspaView` opens on To; a pre-filled recipient (the Address Book) on From, with Back still reaching To; a
  payment request on From with no Back to To (its recipient is the request's, signed) (a request's Amount has the amount fixed: no
  keypad, the request summary instead); From is skipped when it's fixed (an address's own Send,
  `lockedSource`); Compound UTXOs opens on the Review.
- The chat's Send KAS steps (`ChatDetailView.paymentSheet`, `PaymentStep`) open under the composer, the keyboard's size
  (owner, 2026-12-08: `paymentPanel`, `KeyboardHeightMemory`; a full-screen sheet before), slim (`SendStepScreen(compact:)`:
  one header line with Continue in it; the keypad and fee editor `compact` too); typing a message closes them. No To step (the
  recipient is the chat): it opens on From, with a "To <name>" chip above the question, then
  Amount with the To and From chips, and its Review also holds
  the encrypted memo field (it changes the fee, so a Max amount is worked out again), the
  empty-chatting-address warning and the dust warning.

A request can be for **Any Amount** (owner, 2026-12-14: Request Payment's Exact Amount / Any Amount pills): its link has no
`amount` (`PaymentRequest.isAnyAmount`, `amountSompi` 0) and Send Kaspa shows the keypad for it; K before 5.6, K Desktop and
K Android don't read such a link as a request until they learn it.
Every payment request is paid here, on Send Kaspa with it filled in, wherever it was tapped,
pasted or scanned (since 2026-11-21: KaPay is retired, so `KaPayHandoff` is gone;
`KaChatLinkRouter.openPaymentRequest`). Your own request shows itself. A request's QR holds its
https link; `kapay://pay/...` links older apps made still open here.

**Multi Send** (owner, 2026-12-15; From's own list since 2026-12-17, the Normal Send / Multi Send question gone): two or more addresses ticked on From
send to one place in one transaction (`isMulti`, `picks`, `setPicks`; one ticked is an ordinary send from it, its `source`;
`OwnAddressList(picks:)`: funded addresses only, Select All, what they hold together). `KasiaTransactionBuilder.planMultiSend` takes only as many
of the picked addresses as the amount needs: quantum-protected ones first, each whole, then regular ones, the Chatting Address last. What's left
goes back to the last regular one spent from, or to a fresh quantum slot when it's a quantum one's. The Review lists every address with what leaves it
(they add up to Total) and where the rest goes. No Coin Control; a payment request is paid from one address.
`ChatService+MultiSend.swift` sends it. Check any change with `MultiSendSelfTest` (`KACHAT_MULTI_SEND_TEST=1`).

Every send has a **From** step: Chatting Address (the default) or Choose an Address
(`OwnAddressList`: every address of the account, each marked Used or Unused), so it is always
plain which address the Kaspa leaves. Request Payment (`CreatePaymentRequestView`) is steps
too: "Where do you want to be paid?" (Fresh Address, or Choose an Address with `OwnAddressList`
on the screen), "How much?" on the keypad, then a review with the memo; its bottom button is Copy
Payment Request (Share sits under the memo). There is no "primary spending
address" in the UI and no Chats Payment Privacy (removed 2026-10-13: no fresh-address offers to
contacts; payments go to the contact's chatting address; other clients' `addr_pool` envelopes are
swallowed). A 1:1 chat payment From a spending address is a plain transfer plus a `payment_notice`
from the chatting address, so it shows in the chat on both sides (MESSAGING.md). Wallet has one Manage Addresses card; Manage Addresses lists the chatting address
first, then the spending addresses. Each address there is a card like the Total Balance card (owner, 2026-11-26:
`ManagedAddressCard`): its name, balance, worth in your currency, Used / Unused (large; only on an empty address, owner 2026-12-06: one holding a balance is plainly used, the same in `OwnAddressList`) and a Quantum Protected / Not
Quantum Protected tag (`QuantumProtectionTag`, in place of the shield icon), then Copy, Send,
Receive and Rename (no Rename on the Chatting Address), and "Tap to View History"; the address
itself isn't on the card; the quantum tag has its own line under the name, above the balance (owner, 2026-11-30). A quantum address reads Not Quantum Protected once it has sent something out (an input spending from it, which puts its key on chain), never merely for being Used or receiving; Cold Storage marks it at its own broadcast and checks the chain on every reload, the balances-only one too. The ⋮ keeps Send to Chatting Address and Hide, and has Turn Off / On Notifications
(owner, 2026-11-28): Received KAS for that address alone (`AddressActivityNotifier.setAddressSwitch`,
`kachat_receive_notify_muted_<wallet>`; the push registration's watched addresses leave it out). The
Chatting Address gets a ⋮ with only that. A card's ⋮, here, on Manage kUSDT and on Cold Storage's quantum addresses, opens the action button's
panel beside it (owner, 2026-12-03; a half sheet before: `PanelMenuDots`, `ManagedAddressMore`): tap, or hold and slide. So do the options at the top right of every address's page (`AddressOptionsButton`, `AddressOptions`: private key, public key, explorer). Each card says Notifies (bell) or Silent
(`ReceiveNotifyTag`, from `ringsOnReceive`: the master switch, Settings' spending-address switch and
this one). Off keeps that address out of the bell too (owner, 2026-12-01), not only the ping.
**Rename is in place, never a pop-up** (owner, 2026-11-27, `InlineRename` / `InlineRenameField`): Rename turns
the name into a text field with the keyboard up (the button reads Done),
each keystroke is saved, an empty name goes back to the default, and the keyboard going away ends
it. The same on Manage kUSDT, Cold Storage's address cards and its account cards. The history page puts the
full address on its card and has no Send / Receive (kept only when a notification opened it,
`showsSendReceive`). A transaction there offers Add to Portfolio, as Cold Storage's does (owner,
2026-11-30). Every address's history (Chatting Address, Manage Addresses, Cold Storage, multisig) says what each transaction was, with its icon, as the
Explorer tells it (owner, 2026-12-03: `AddressHistoryKind`, `tx.kind`): K Message, Post, Swap…; a payment is Sent, Received or Moved. Kaspa Gifts and Waiting Periods are named there
and in the Explorer (owner, 2026-12-04): a spend shows its contract's script, read for anyone by `CovenantReader`; a send to one
shows only a hash until then, so it's named for whoever made it (`OwnCovenants`, fed by both managers), and for anyone in the
Explorer once it has been spent (`fundedCovenant`, `addressPage`). Nothing is put on chain to mark one, so nobody can tell an
unopened gift from a payment. History opens on the last list read for that address while K runs
(`AddressHistoryMemory`, also Cold Storage's), else the newest 25 first, then up to 200; a history
page's retry takes a fresh connection (`fetchFullTransactionsResult`: a quietly dead pooled
connection held every try, and only a force close brought history back).
A send from a spending address reveals its fresh change slot only when the transaction pays change
to it (`KaspaRpcTransaction.pays(to:)`): a Max send leaves no empty quantum address behind (owner,
2026-11-30).

| Piece | What it is |
|---|---|
| `SendStepHeader` / `SendStepScreen` / `SendContinueButton` / `SendStepQuestion` | A step's header (Back, title, Cancel), its frame with Continue pinned at the bottom (Cancel beside it on a first step), and its big question |
| `SendStepChip` | The "To …" / "From …" glass chip above a step's content (the From and Amount steps, the chat sheet's "To <name>"); `isAddress` shows an address monospaced and cut in the middle |
| `KaspaKeypadAmountEntry` / `KaspaKeypad` / `KeypadAmountText` | The Amount step: the app's own number pad and the big typed amount |
| `SendFeeEditorScreen` | The Review's fee editor (the fee on the keypad, the network minimum, the high-fee warning) |
| `SendRecipientCard` | Address or name, with Paste, Scan QR and Addresses pills under the field and the lookup status. The screen runs the .kachat lookup (`NameServicesClient.resolveEverywhere`) |
| `SendSource` | Where a send comes from: the Chatting Address or a chosen address |
| `OwnAddressList` | The account's addresses (chatting first) as cards with balance and Used / Unused, the picked one checked - the From step and Request Payment's "Where do you want to be paid?" |
| `SelectablePill` | A choice pill, the chosen one filled in (From, Request Payment's address) |
| `KaspaAmountEntry` | The big amount typed on the system keyboard, the KAS / currency switch and Max (screens not yet on the steps) |
| `SendFeeControls` | Network fee, the speed, and Coin Control. With `onEditFee` (the Review) the fee has an Edit pill that opens `SendFeeEditorScreen`; without it, tap the fee to type a custom one |
| `SendInfoPill` | A small one-line pill (available balance, fee) |
| `SendActionButton` | Slide the knob to the right end to send. `requiresSlide: false` makes it a tap, for a step that moves nothing by itself |
| `SwipeUpToSendScrollView` | Wallet's Send Kaspa and a spending address's Send (as in KaChat Wallet): swipe the bottom bar up about a third of the way and the whole screen rises into a full-screen BlockDAG (`BlockDAGAnimationView`) while sending, then Sent with the transaction, or Failed with the error and Try Again. Draws its own header (`SendStepHeader`; with `onBack`, Back and Cancel - the Review step). Debug builds launched with `KACHAT_FAIL_SEND=1` fail every send (`SendFailureSimulation`). Also the chat's Send KAS sheet. `dismissSystemKeyboard()` puts any keyboard away |

Change these pieces rather than one screen, so the screens stay matched.

- **Gift Kaspa** (owner, 2026-12-04; link only since 2026-12-03's "strictly just be link based": no chat card; a chat's + > Send > Kaspa Gift only opens the same steps, owner 2026-12-07): K's first hot-wallet covenant.
  Transact > Send > Gift Kaspa (`WithdrawKaspaView(isGift:)`) opens on From (owner, 2026-12-06), then the amount with a From pill and an Expires pill over the keypad (a tap on either goes to its own step and back;
  owner, 2026-12-08: time frames are never a row of pills anywhere in K; Expires lists 5 minutes to a year, a week to start with, and Choose a
  Date opens the calendar there), then the Review, then straight to its QR code with Copy Link under it (`KaspaGiftQR`), no Sent screen. Someone with K scans it with Receive's **Receive Kaspa
  Gift** (`KaspaGiftReceiveView`, Paste too); anyone else opens the link, which says how to get K. The first to open it gets it, on their Chatting Address. Not opened in time, it
  comes back the next time K is open. **No indexer may have a part in it** (owner).
  The gifts given are under Kaspa Hub > **Covenants** > Kaspa Gifts (owner, 2026-12-07: a gift is a covenant, so its Kaspa is seen there; `AppTab.covenants`, slug `covenants`, `MoneyRulesView`, `KaspaGiftsView` with `GivenGiftsSection`; on the Referral Link screen for a day before) and kept for good: what's still waiting in all, each one's state, its QR code again, Take It Back.
  At its bottom, Send (Gift Kaspa) on the left and Receive (the camera) on the right (owner, 2026-12-04).
  `KaspaGift` (the script, byte for byte what silverc makes of `contracts/kaspa_gift.sil`), `KaspaGiftLink` (a one-time key made from the words; its code is after the `#`, so
  the site never sees it), `KaspaGiftManager` (gifts are saved before their Kaspa moves: `kachat_gifts_given_<wallet>`; `run()` on every activation finds the ones only the words know of and sends the note that brings one back
  from the words, finds sends whose answer was lost and takes expired ones back), Views/Contacts/KaspaGiftViews.swift, MESSAGING.md "Kaspa Gifts". What's shown is only what the node says.
  A tapped link waits for sign-in (`KaspaGiftLinkRouter`, `KaspaGiftLinkPresenter`).
  **A gift or invite makes a chat on both sides** (owner, 2026-12-07; `GiftRequestChat.postNote`, a `.note` card): whoever opens it
  gets the giver's chat in Chats, accepted (read: they did it), with "Sent you a gift: 5 KAS" / "Invited you to K." (the giver is in the gift's script,
  the inviter in the link); the giver gets the opener's chat in Message & Gift Requests with "Opened your gift: 5 KAS" / "Joined K
  with your invite." (`GiftLinkWatch.announceOpened`); the push comes before the REST history has the spend, so K reads again over 5 minutes (`GiftLinkWatch.followOpened`, also when a funded link's Kaspa is seen gone with no spend in the history yet), moved to Chats by a reply or Accept. Rows are this phone's only; a deleted or
  blocked chat never comes back for one. They're drawn as a payment card with a 🎁 (🎉 for an invite) and the amount large (`giftNoteCard`); a spend's 0 block time is now, never 1969 (`redateEpochRows` fixes older rows).
  A new account made from a gift or invite link has it pop up as the account opens (owner, 2026-12-30), before the backup is asked for. It needs the site's `/gift/*` page (KACHAT_APP_LINKS.md).
  **Check any change to the script or its spends** with `KaspaGiftSelfTest` and `scripts/kaspa_gift_check` (Kaspa's own script engine).
  **Opened notices** (owner, 2026-12-05, the indexer's only part in gifts and invites: "for this alone we can introduce the indexer to have
  notifications when closed"): the waiting gift and invite link addresses go to the push service as `gift_addresses` (`GiftLinkWatch`, at most 100),
  which pushes `gift_opened` when one is spent (kachat-indexer docs/GIFT_OPENED_PUSH.md); the extension words it from `shared_gift_links_v1`
  ("alice opened your gift: 5 KAS", "alice joined K with your invite.", a take-back silent). K itself files the bell row and a banner when it sees one
  opened (`GiftLinkWatch.announceOpened`), naming the opener by your name for them or a username confirmed on chain. Nothing else may use the indexer.

- **Gift Requests** (owner, 2026-12-05): a permanent "request a gift" link for a bio (`https://share.kdigitalfreedom.app/ask/<chatting address>`,
  `kachat://ask/`, `GiftAskLink`). Someone new taps it, makes an account and asks (`GiftAskView`); the owner
  sees each request with what K knows (New Account, Username, Asked Before) and gifts with Send Kaspa (any address, any amount) or ignores it
  (`GiftRequestsView`: Profile's **Referral Link** button, at the right under the banner, owner 2026-12-06; a Wallet square for a day before). **Its request pot is a covenant** (`contracts/gift_request_pot.sil`, and since 2026-12-19 a quantum-safe version 2 beside it: see "Quantum-safe private chats";
  `GiftRequestPot` in Services/GiftRequestPot.swift): its address comes from the owner's chatting key alone (a deliberate exception to the
  covenant key rule, as gifts: the link is just the address); `ask` needs no key and must send the coin straight back to the pot, less at
  most 0.0025 KAS, at most once every **ten minutes** per coin, never below 0.1 KAS, carrying the note sealed to the owner and **signed by the
  asker's chatting key** (`GiftRequestNote`, `kchat:1:giftask:`, payload at most 700 bytes so a request always fits the fee cap); only the
  owner's `takeOut` moves it anywhere. The owner's K keeps the pot as **up to 5 coins** (owner, 2026-12-06: 5 requests back to back, then about one
  every 2 minutes; `GiftRequestManager.keepCoins`, `GiftRequestPot.coinCount`: fewer when the pot is too small for the split's storage mass,
  remade only when a coin is unusable or the count is off by two, so it doesn't churn). Spam can burn at most about 1.8 KAS a day; the owner's
  answer to spam is Take Out, which closes the link (audit 2026-12-05-2 H1 asked for one coin, 0.36 KAS a day). The link takes requests while the pot can pay for one. A request that comes during a wait doesn't hold the screen (owner, 2026-12-06):
  Ask closes it, the link's owner joins the asker's chat list at once, accepted, as New Chat adds someone,
  and what they asked is their own message there ("You asked for a gift", row id `GiftRequestChat.askId`, since its transaction isn't
  known yet), which counts down to its turn ("Request your gift in 1:42", owner 2026-12-06: no toast; `GiftRequestCountdown` holds the
  state the row reads), then sends it; one that can't go says why on that message. **A request is a chat** (owner,
  2026-12-06: "it is them chatting with you already"): on the owner's side the request lands in Message Requests (owner, 2026-12-07; not accepted, audit 2026-12-07 M1), with their message as a card
  (`GiftRequestChat`, `MessageBubbleView.giftRequestBubble`) that rings and counts like a message, and Send a Gift opens the chat's Send KAS
  (any From address; the payment notice shows it to them), then reads Gifted. Nothing is sent for it: the row's txid is the request's, and
  only this phone knows it's one (`kachat_gift_request_rows_v1_<wallet>`). K reads the pot every two minutes or so while open once the link
  has held Kaspa (`checkWhileOpen`, on the sweep's beat), so requests come in without Referral Link open. No row in Profile's bell for a request
  (owner, 2026-12-06: it's a chat, ringing like a message); rows older builds filed there are removed. That screen has no Waiting /
  Gifted / Ignored squares any more (the chat is the request; delete the chat to drop it): it's the link, the pot, then Gifts You've Given.
  It's kept (`GiftRequestAsker.pending`), going out the next
  time K opens if K closed (`resumePending`, on every activation, through the same countdown); a failed read during the wait waits
  and asks again.
  The owner's K reads the pot's history from the Kaspa REST API and opens each note (`GiftRequestManager`); someone new asks with
  `GiftRequestAsker` (a phone mark per pot and the pots asked are in the Keychain, `GiftRequestPhone`). No indexer or server. **Check any
  change to the contract or its spends** with `GiftRequestSelfTest` and `scripts/gift_request_check` (Kaspa's own rules; thieves' cases must
  fail). On in every build since 2026-12-05 (owner: mainnet, while K is in TestFlight; `GiftRequests.isPreview` is the one switch), in
  all 19 languages. The site serves `/ask/` (links repo 47e73cd). Histories and the Explorer call a request Gift Request
  (`CovenantReader`). With K closed, the push service sends `gift_request` for the pot (`gift_request_pots`, registered once the pot
  held Kaspa; indexer docs/GIFT_REQUEST_PUSH.md, open); a tap opens the asker's chat. The push comes once the request is
  accepted, often before the REST API lists it, so K reads the pot again until the push's `tx_id` is in (owner, 2026-12-09:
  `GiftRequestManager.follow`, 3 s to 2 minutes; a tap waits up to 25 s, `waitForRequest`), never once and then two minutes later. A gift or invite opened
  (thread `gifts`, and its bell row) opens Kaspa Gifts (`GiftsRoute`); every Wallet route clears what's pushed (`clearPushed`). An invite
  paid back to the shared pot is never announced as opened (`shared_invite_pot_v1`). The sign-in screen shows a waiting gift, invite or
  gift request link as a solid teal card (`LinkWaitingCard`, owner 2026-12-05: the tinted line could be missed). Whether an account is
  new is asked of REST, then the node; with no answer, one made since K opened counts as new (`createdThisLaunch`). K Desktop reads them since 5.5 (51) (`https://desktop.kachat.app/#ask/<address>`, the share page's Open K Desktop on a computer) and K Android since 5.5 build 6 (`kachat://ask/` and the `/ask/` App Link).

- **Invites** (owner, 2026-12-04, INVITES.md; on chain in MESSAGING.md, "Invites"): whoever owns a username gives someone new 0.2 KAS out of a shared pot anyone can add to and nobody can take from: one a week, up to 5 saved.
  Chats' **Invite**, under Select, for username owners and nowhere else (owner, 2026-12-04, `InviteChatsButton`, `KachatExpiredNamesModel.ownsAny`; `InvitesView`: Invites Ready, Shared Pot with Add, Your Invites, Invite Someone, then its QR code and Copy Link). A link is a gift's link with another code
  (`KaspaGiftLinkRouter.Link.invite`, `InviteOpenView`: Open, then Say Hi to whoever sent it). **No indexer or server may have a part in it.** `InviteContracts.swift` is written by `scripts/invite_check/compile.py`: **once a pot holds
  Kaspa, nothing that goes into it may change**. Check any change to `contracts/invite_*.sil` or their spends with `contracts/invite_test.rs`, `InviteSelfTest` and `scripts/invite_check`.
  A username sent to its own owner is invites being made (`KachatNames.Event.isInvite`), never a transfer. Renewing, listing or moving one starts its count over: its page offers Keep Them first (`InviteKeepNote`).
  Debug builds launched with `KACHAT_FAKE_INVITES=1` show three that aren't there and send nothing.

- **On mainnet Covenants lists both vaults dimmed, tagged Testnet Only** (owner, 2026-12-20), opening nothing, with a Testnet switch under them (Settings > Advanced's,
  applied at the next launch; `MoneyRulesView.testnetSwitch`).
- **Vault**, shown as **Timed Vaults** (owner, 2026-12-14, K 5.6; **testnet only** until the owner says mainnet, `WaitingPeriodManager.isComingSoon`):
  Waiting Period became the Vault (nobody had used it; the Swift types keep the old names). Withdrawals wait; only a separate
  12-word **Recovery Phrase** (`VaultRecovery`: the recovery key `m/44'/111111'/0'/0/0` signs, the **Safe Address** is a
  script address of `m/22'/111111'/0'/0/0`'s key; K keeps only the public keys and the Trusted Address, on this phone) cancels them or sweeps the vault, and only to the Safe Address; Move from Safe Address
  spends it with the phrase. A cancelled withdrawal is in the Safe Address, never back in the vault. Contracts
  `contracts/vault.sil`, `vault_hold.sil`, `vault_safe.sil`; MESSAGING.md "Covenants: Vault". **Check any change** with `WaitingPeriodSelfTest`
  (`KACHAT_WAITING_OUT`; run compile.py first for its silverc comparison) and `scripts/vault_check` (295 of 295 on 2026-12-31, with K's JSON; it
  builds with gift_request_check's Cargo.lock, a dependency was yanked).
  The Recovery Phrase has a Copy on testnet only (owner, 2026-12-17); on mainnet it's never copied.
  **Trusted Address** (owner, 2026-12-15): the vault's setup has Choose a Trusted Address before the Recovery Phrase (owner, 2026-12-17: nobody writes a phrase down only to find they have no address yet; never this account's own,
  `VaultRecovery.trustedScript`; a pill for a fresh one of its own was tried and dropped the same day: whoever has the account's
  words could then skip the wait), written into every contract. Only Cancel closes
  setup until the vault is made, never a swipe down. Timed Vault Details has its card and
  **I Lost My Recovery Phrase** (`planEscape`): the account's words send the vault, its holds and the Safe
  Address (now a contract: the phrase's key anywhere, the account's escape key to the Trusted Address only) to the Trusted
  Address at once, then the reset.
  **Reset** (owner, 2026-12-16, `VaultResetView`, `planReset`): Reset Timed Vaults, red, in Vault Actions, always there with a setup. It lists
  every vault of the setup and the Safe Address with what each still holds, read again on the foreground beat, and goes on only once nothing
  holds Kaspa or is waiting to leave; its Review deletes the vaults for good and brings the whole backup back, then the new Recovery Phrase,
  Trusted Address and vault are set up right there. Nothing ever asks for a reset but I Lost My Recovery Phrase's end. Its red warning (these
  vaults can't be recovered, Kaspa sent to them later can be lost for good) needs a tick before Continue (owner: "very clear"); keep it.
  **Everything is found from the words and any full node's UTXO set** (owner, 2026-12-16: "always retrievable regardless if an archival api
  transaction history is gone"): never make finding Kaspa depend on history. A rule's hold address is the same whoever a withdrawal is for
  (`WaitingPeriod.holdRedeem`); who it's for is proved by the transaction that started it (`proof`, kept in `Hold`, read back from history when K
  doesn't have it). `restoreFromData` reads every rule's address, hold and Safe Address; `noteHolds` puts any hold the node shows on the
  list, with no recipient ("Unknown Recipient") when none can be found: it can only be put back, cancelled or escaped. An empty vault found
  with no history hands out no address (`isPlaceKnown`).
  **Speed Up and Put Back in Vault** (owner, 2026-12-16): a hold's card has Speed Up (`planHurry`, the Recovery Phrase, at once to who it's for)
  and Cancel, which asks Put Back in Vault (`planBack`, the account's words alone) or Send to Safe Address (`planCancel`, the Recovery Phrase).
  Put Back goes straight to the address the vault is on now (owner, 2026-12-21): the hold's `back` takes any later rule, proved against `ahead`,
  a tree of the later rules' scripts (`WaitingPeriod.Ahead`), so nothing walks it on from a used address any more.
  With K closed nothing sends a withdrawal: no node keeps a transaction for later, and the owner said no to the push server doing it
  (2026-12-16). The contract lets anyone push one through once its wait is over.
  **Every rule has keys of its own from the Recovery Phrase** (`WaitingPeriod.Place`): a new Safe Address for every withdrawal, and a recovery
  key shown once that opens nothing else, each the phrase's key plus a tweak made from its public half (never on chain itself). Safe
  Addresses are emptied whole; a sweep moves the vault to its next rule; `safeCoins` reads every one the vaults may have used, and a vault
  can't be deleted while one of its own holds Kaspa. Data coins' version 3; vaults of earlier contracts (testnet) aren't read. It replaced Start Over. Vaults made before it
  (testnet) aren't read.
  **Every vault has its own keys** (owner, 2026-12-15, `VaultID`: its setup, its marker's slot, a random number and its wait, in
  one whole number; everything is filed by it, never by the wait). Two vaults never share a key, the same wait or not; vaults from
  before (testnet) aren't read. A phrase with its Trusted Address is a **setup** (`generation`; `VaultRecovery.setups`, one in use).
  **Vault Actions** (owner, 2026-12-16; Vault Options until 2026-12-17): one pill at the bottom, the only button with no vault yet too (both kinds: Create and Scan for Past Vaults are in it then), holds Add Timed Vault, Timed Vault Details, Vault Addresses (`VaultAddressesView`, both
  kinds: every address a vault has with what each holds, all read from a node as it opens, and anything found is the vault's again; only to look at,
  never to deposit to), How Timed Vaults Work and Reset (a pill, a ?
  and top right buttons before). **One list of vaults** (owner, 2026-12-16; Open and Closed pills for a day before, whose closed vaults are read back into the list).
  Several waits share one setup: the main backup (about 10 KAS) covers them all, and each vault adds only its small marker coin.
  **Delete for Good** (an empty vault's ⋮) returns that vault's marker alone: the Recovery Phrase, the Trusted Address and the main backup
  stay, with the last vault gone too; only Reset gives them back. An older build's Start Over left its setup's vaults behind;
  such a vault (`isRetired`) offers only Send to Trusted Address. What's owed back is tried until none is left on chain (`settleReturns`, `owedMarkers`, `owedSetups`).
  A tap on a vault's card opens its **history** (`VaultHistoryView`, `history(of:)`): every transaction across its used addresses
  and its withdrawals, from the Kaspa REST API.
  **Restoring from the UTXO set alone** (owner, 2026-12-15: history isn't on every node): nothing is typed. Every vault keeps a
  marker coin (`VaultMarker`: 0.2 KAS plus its wait in minutes and its random number, XORed with a mask from the words, at one of 32
  KIP-22 addresses),
  and the account keeps 35 **data coins** (`VaultData`: 0.2 KAS plus three bytes each, about 10 KAS per account, not per vault)
  holding the Recovery Phrase's two public keys and the Trusted Address, scrambled with the words, with a check. Each vault
  setup is a **generation** (`generation`, `kachat_vault_generation_<account>`) with addresses, streams and an escape key of its
  own, so nothing links two setups. They're **paid by
  another address than the Chatting Address**, quantum or regular (`payerIndex`): one ordinary send from it fills a temporary
  KIP-22 address made from the words (`fund`, per setup), which pays the 35 data coins, each transaction spending the change of
  the one before; what's left on it, and every coin of a deleted vault, goes back to a fresh quantum address when a quantum one
  paid, else the regular one (`homeForReturns`). Sent when the vault is made.
  With no setup on the phone, `run` finds every complete generation and brings all their vaults back
  (`restoreFromData`; one read an hour for an account with none). The sends and how far along each is come from its history after
  (`unread`: no Receive until then).
  Nothing is read from history (the sealed record that needed it is gone, and so is the typed restore).
  **A vault card has Receive, not Add Kaspa** (owner, 2026-12-15, `WaitingPeriodReceiveView`): the address it takes Kaspa at now,
  with its QR, and **Add Kaspa** under it: Send Kaspa with that address fixed, starting on From (every address but the Chatting Address). K never pays a vault from the Chatting Address: not the backup, not a marker, and Wallet's Send to one of the
  account's own vault addresses (`paysOwnVault`) lists every other address and refuses it.
  Nothing comes out to it by itself either: Take Out and Move from Safe Address's shortcut go to a fresh quantum address reserved
  for that (`freshTakeOutAddress`, given again until used; never Receive's).
  **Nothing goes on chain without its Review** (owner, 2026-12-15: "the same review screen like normal send transactions, so you know
  exactly what is paying from what address"). Every vault action is a plan (`VaultPlan`, `planDelete` / `planCreate` /
  `planBackup` / `planRepair` / `planCancel` / `planSweep` / `planEscape` / `planMoveFromSafe`): its exact transactions, built before
  anything goes. `VaultActionView` (VaultActionViews.swift) shows From, To, fee and every transaction, then swipe up, each transaction as
  it goes out (`VaultStepsList`, `SwipeUpToSendScrollView`'s `working`) and its explorer link. A new vault action is a new plan, never a direct
  send. What K does alone pays for itself from the vault's own coins (a withdrawal whose wait is over, Kaspa moved on from a used
  address, a return that didn't finish) and is in the bell; nothing is paid from an address by itself: a missing backup is said (`needsBackup`,
  `checkBackup`, `VaultBackupCard`) and Back Up Again has its Review. While an action runs (`isActing`) the loop keeps away. A Review paid by the vault's own backup says so first, and how that Kaspa got
  there (`paidBy`); Timed Vault Details > Vault Backup (`VaultBackupView`) lists every backup coin and its address.
  **Restorable is part of making a vault** (owner, 2026-12-15): setup **starts** with Back Up Your Vault, picking the address that
  pays, quantum or regular; Continue is off until it holds `backupNeeds()` (13.5 KAS, the most the backup and first marker can cost, more while the network is busy;
  about 10 KAS stays). After that come the Trusted Address, the Recovery Phrase and its check, then the backup's Review (its From row has Change, which lists the payers again, until something was sent: owner, 2026-12-15), then each coin with progress, and the vault is saved only
  once every one went; the payer is remembered (`rememberPayer`). After a wait is picked, setup asks which address pays
  that vault's marker coin (owner, 2026-12-16: never the first backup's by itself; nothing picked to start with, `VaultPayerList`, at least 1 KAS
  on it, `markerPayerSompi`), then its Review, whose Change goes back there.
  Coins coming back from a deleted vault are quiet (owner, 2026-12-15): each is marked K's own before it goes
  (`markOwnTransaction`) and noted in `shared_quiet_receives_v1` (`QuietReceives`), which the push extension silences; one
  notice, Timed Vault Deleted, says the total (`announceReturned`). Push `vault_addresses` / `vault_spent` (kachat-indexer docs/VAULT_SPENT_PUSH.md, done); K's own checks
  are the fallback. **Anything a vault does that this phone didn't rings once**, moves within it too (owner, 2026-12-31, `VaultSpends`, `warnMoving`): every
  vault transaction goes out through `submit`, which notes it first, so your own never rings. That's the owner's answer to fees being burned with
  stolen words; the contract stays as it is. The wait is a days / hours / minutes wheel (owner, 2026-12-14: whole minutes, 10 minutes to 30 days,
  `WaitingPeriod.isValid`); a vault's marker coin carries its wait, so keep `VaultMarker`'s amounts and slots.
  While Kaspa is on hold to send (`WaitingPeriodManager.waiting`), the dock's Wallet has a red dot (`AppTabBadge`) and a banner,
  Kaspa Is on Hold to Send, drops in from the top over any tab as iOS's do (`VaultHoldDropBanner` on MainTabView, owner
  2026-12-14): when K opens or a new hold starts; swiped up it goes until K next opens; a tap opens Timed Vaults (`VaultsRoute`).
  The path down has red dots too: Wallet's Covenants square (`WalletSquare.dot`) and the Timed Vaults row in Covenants (`RedDot`).
  A vault's chain is 1,000 addresses, one per send (owner, 2026-12-14, `addressesLeft`): from 10 left its card warns; the last
  must send everything (`Failure.lastAddress`; a typed amount that is everything counts). A vault never sends to itself (owner, 2026-12-16, `isOwn`:
  its own addresses and its holds' are refused at To and before the send; another Timed Vault's is fine, an Inheritance Vault's never, as its
  date could pass before the wait does); once it has sent, Add Kaspa is refused (`Deposit.usedUp`), the card reads Not
  Quantum Protected, and Kaspa still on it is to be swept to the Safe Address.
  What follows about Waiting Period describes the same machinery.
  **After the 2026-12-16 audit** (AUDIT_2026-12-16.md; the owner approved the contract changes): what leaves a vault for good may pay 1 KAS in fees
  (`maxExitFeeSompi`; an escape a hundredth of what moves, 0.1 to 1 KAS, `maxEscapeFeeSompi`, owner 2026-12-31) at the node's own rate (`urgentRate`); the Trusted Address is in the contracts only as a hash with a secret of the words'
  (`trustedSecret`); the last rule leads to its own Safe Address (`isLast`); key names start `mainnet:`, or on testnet `testnet4:` for Timed Vaults (since 2026-12-31) and `testnet2:` for Inheritance Vaults (`CovenantKeys.name`; raise
  testnet's number, and the saved keys' `_v6_` (Timed) or `_v4_` (Inheritance), with every change of that kind's contracts). **Specks** (0.05 KAS or less on an address, `isWorthMoving`) count as
  nothing and never stop a plan: anyone can send one. An empty read never forgets a vault that held Kaspa. A setup is saved before its first payment
  and finished or given back; vaults other phones made are added from their markers. Never give back a backup that can't be read.
- **Inheritance Vaults** (owner, 2026-12-16, the name too; Wallet > Covenants; **testnet only** until the owner says mainnet, `InheritanceManager.isComingSoon`): a vault that
  goes to a **Trusted Address** if its owner stops checking in. No second key: Check In starts the limit again (1 month to 2 years since 2026-12-30,
  `longestNewMonths`; testnet's older ones of up to 10 years are still read), End Early
  sends everything to the **Reset Address**, and nothing else can ever move it. `Inheritance.swift` (the contract, its seal, backup and beacon),
  `InheritanceManager.swift`, `InheritanceViews.swift`; `contracts/inheritance*.sil`; MESSAGING.md "Covenants: Inheritance Vaults". **No server and no
  history may have a part in it**: everything is found on any full node. **Check any change** with `InheritanceSelfTest`
  (`KACHAT_INHERIT_OUT`; run scripts/inheritance_check/compile.py first) and `scripts/inheritance_check` (152 of 152 on 2026-12-16).
  - **The end is a date (a UTC day), never an age in blocks**: limits are years, and a faster block rate would bring a count of blocks forward.
    Testnet also offers a vault of five minutes, to go through everything, claim and all (`InheritanceID.testMinutes`, owner 2026-12-16): never on
    mainnet. The same contract counts it in minutes (`unit`, `InheritanceClock`; a "day" in the code is one of either); its limit is 8, as the
    network's clock is about 2 minutes behind (`lag`). One day (`testDay`) was offered for a few hours before: still read, not made.
    `limitDays` and the day grid can never change: a vault's address depends on its day, and it's found by trying each day since it was made.
  - A vault's address changes with every check-in, so Receive works it out each time (`depositAddress`); all that's in one ends the same day.
  - **An open Receive follows the vault** (vault test 2026-12-20, both kinds): it works its address out again when the vault moves on (a check-in or
    withdrawal, here or on another phone with the same words), after Add Kaspa, and at the Add Kaspa tap itself, never showing an address the vault left.
  - **Nothing outside the Kaspa network** (owner, 2026-12-16: the inheritance code, handed to whoever it was for, was built and removed the same
    day). Whoever it's left to has only the Trusted Address: K looks at the **beacon** of every address of the account, Cold Storage's too
    (`InheritanceBeacon`, an address made from the Trusted Address alone), and lists what it finds under Left to You, with Claim once it's over.
    Look Up a Trusted Address, in Vault Actions (owner, 2026-12-17; an icon at the top right before), is for one in another wallet. Anyone who knows the address can see the vault; setup says so.
  - Nothing sends it by itself when its owner is gone: no node keeps a transaction for later. Any K can push it, only to the Trusted Address.
  - Coins at a beacon or a marker can be anyone's: believe one only when its vault holds Kaspa (`find`, `restore`).
  - A tap on a card opens that vault's history (`InheritanceHistoryView`, `readHistory`: every day's address it has been at, from the REST API, only to
    show it); Details > History has every vault's, deleted ones' too (`Saved.moves`, kept on the phone).
  - Vault Backup in its details says what each part on chain is for (`InheritanceBackupView`, on Timed Vaults' `VaultBackupList`).
  - **An empty list isn't "none" until a node said so** (2026-12-16: an account deleted and imported again showed no vaults for an hour): `VaultLook` starts
    over at every sign-in, no keys or no answer is never "none", and no first vault is made (Timed Vaults' `planBackup` too) before looking on chain:
    taken for a try given up, the backup of vaults not found yet would be sent back. Never loosen that. Scan for Past Vaults also takes back a backup that stopped
    halfway on a lost phone (`noteUnfinishedSetups`, owner 2026-12-17; a day old for Inheritance Vaults, half an hour for Timed Vaults, never with a vault's marker there). It's in both empty screens'
    Vault Actions (owner, 2026-12-16, `vaultScanMessage`; `VaultActionsRoom` says Scanning… during K's own look), and they fit with no scrolling: the icon, then the words, shrink (`introPage`).
  - **Each vault is paid for from an address of its own** (owner, 2026-12-16, `InheritanceData.fund`): an heir can't follow theirs to the others. The
    first one's also pays for the Reset Address's coins; ones that go missing are re-sent from the setup's own (`resetFundKey`), and Back Up Again
    repairs one part per Review. Never pay for two vaults from one funding address. What still links vaults: the shared Reset Address, public after a
    check-in, an early end or a delete, and the same payer (the payer step says so).
  - The first setup's number comes from the Reset Address's hash (`firstSetup`), so a reset and a reinstall rarely reuse a scrambling stream, with no
    history asked. Slots are picked at random, and two vaults may share one (two phones, the same words): `restore()` reads them all and merges what
    isn't on this phone.
  - **Where Kaspa can't go** (owner, 2026-12-16): no send in K goes to an Inheritance Vault address whose date has passed (`hasEnded`: hot, Cold
    Storage, multisig, from a Safe Address), and the Review of one says that address's own date (`depositNote`). The Reset Address is never the
    Trusted Address, nor one of the account's vaults (`isVault`). Neither kind of vault is deleted or reset while a Timed Vault's withdrawal is on
    its way to it (`WaitingPeriodManager.isExpected`): it would arrive where K no longer looks.
  - Ends show as local date and time (`InheritanceText.day`): 00:00 UTC is the evening before in America. The testnet limits are never believed on
    mainnet (`isValid(on:)`), and the owner's reminders never wait for what others left (a stranger could flood that look).
  - A late check-in still works until somebody claims: the owner's K never claims by itself. Reminders (90 days before with a limit of 6 months or more, 30, 7 and 1, and the day)
    stay through Log Out.
  - **Every vault has its own Trusted Address; one Reset Address works for all** (owner, 2026-12-16; one of each for all before that day): and its own
    keys and seal (`InheritanceID.place`), so whoever one is left to sees nothing of the others. Making one asks who pays, who it's for, the Reset
    Address (the first time only), the limit, then one Review (`planCreate`). Its backup is 12 coins for the owner, 8 for the Trusted Address and a
    marker (about 8 KAS, back when it's deleted); the Reset Address's 12 (about 3 KAS) come back with Reset (in Vault Actions, the one pill at the
    bottom, as Timed Vaults'), only with every vault empty. The order coins go out in can't change: whatever it stops at can be taken back
    (`payments`, `settleUnfinished`, `settleReturns`).
- **Covenants are Coming Soon** (owner, 2026-12-04: gifts first, then invites from them, then the release; no work on other covenants until asked).
  `WaitingPeriodManager.isComingSoon`: nothing new goes under a waiting period on mainnet, where Covenants lists both vaults dimmed and tagged Testnet Only with a Testnet switch (see "On mainnet Covenants lists both vaults" above); they work on testnet. Anyone who already has Kaspa under one still gets its screens, without Add Kaspa, to
  send or take it out, and it keeps running: never drop that. What follows is how it works once it's out.
- **Covenants** (owner, 2026-12-04; called Money Rules for an hour, which the code names still say): a Kaspa Hub section (owner, 2026-12-07; a Wallet square before, and Wallet's other four squares are two across since) holding rules for your Kaspa that the network itself keeps, a row for each kind
  (`MoneyRulesView`, Views/Contacts/MoneyRulesViews.swift). The first is **Waiting Period** (`WaitingPeriodsView`): every send from it waits 10 minutes to a week and can be cancelled
  until it leaves. **No indexer may have a part in it**, as with gifts.
  `WaitingPeriod` (the scripts, byte for byte what silverc makes of `contracts/vault*.sil`, and its three transactions), `WaitingPeriodManager` (what each rule holds, sends on
  hold, `run()` on every activation, on the beat and in the background task: it lets through the ones whose wait is over by the node's DAA score). Adding Kaspa is Send Kaspa to
  the rule's address (`WithdrawKaspaView(recipientIsFixed:)`); sending from it is Send Kaspa with `rule:` (no From, no fee to pick, ends "On Hold"). Take Out is a send to a fresh
  quantum address of your own (never the Chatting Address, owner 2026-12-15), waiting like any other. **Quantum resistant after every send** (owner, 2026-12-04): a wait is a chain of 1,000 addresses, each naming the next, and what isn't sent, or
  comes back from a cancel, can only go to the next, whose key nobody has seen; `moveOn` takes along whatever is left on one already used. Never put Kaspa on a rule below the current one
  (`depositAddress`). Keys are `CovenantKeys.root()`'s, from the words: never from the chatting key, which is on chain (gift links too). Everything comes back from the words, so
  `WaitingPeriod.choices` (add, never change or drop), `chainLength` and the key names can never change.
  K has to be open to push a send through, so a local notification says when (thread `money-rules`, opens Wallet > Covenants). A send found that this phone didn't start
  warns. It can't protect from someone with the seed, and its screen says so.
  **Check any change to the scripts or their spends** with `WaitingPeriodSelfTest` and `scripts/vault_check` (Kaspa's own script engine; it signs as a thief with the key).
  Debug builds launched with `KACHAT_FAKE_WAITING=1` show 100 KAS that isn't there under two rules and send nothing.

### Swap

**K offers no exchange of its own** (owner, 2026-12-17, App Review's second 3.1.5(iii) round, 5.5.1 and 5.6): ChangeNOW, the
native kUSDT swap and card buying are off everywhere (`ExchangeAvailability.nativeExchanges = false`; an order under way no longer
brings card buying back), so Transact has no Swap or Buy. Trestly's own site is a Kaspa Hub section (`AppTab.trestly`, Open Trestly →
`TrestlyConnectSheet`, one address connected, every trade approved in K), hidden where Trestly's terms say it can't operate
(`.trestlySite`: not the UK, Russia, Belarus). What follows describes the gating as it was, kept for when they come back.

**By App Store country** (owner, 2026-12-15, App Review 3.1.5(iii) for 5.5.1): `ExchangeAvailability` reads the Apple ID's
App Store country (StoreKit `Storefront`, remembered in `kachat_storefront_country_v1`) and each exchange feature shows only
where its provider may be offered. Hidden, never greyed out; no answer offers nothing (debug builds act as the US, or
`KACHAT_STOREFRONT=GBR`). ChangeNOW (Other Cryptos, Buy Kaspa with Crypto's coins): not US, UK, India, Russia, Belarus (its
terms, section 11). Card buy (`DebitCardBuy.isOffered`, Stripe's onramp): US and EU only, or to follow an order under way.
kUSDT pool (Swap's kUSDT, Swap Stablecoins, Open Trestly): not UK, Russia, Belarus (Trestly's terms, section 5). The UK has
none (FCA promotion rules). Transact drops Swap or Buy when nothing is left in them; a chat's funding Buy Kaspa hides when
there's nothing to buy with (`BuyKaspaFlow.offersBuying`). History, sends and holdings show everywhere.
With one swap left (the kUSDT pool where ChangeNOW is hidden, or the reverse) Swap opens it straight, no question
(`SwapStartSheet`), and Buy Kaspa with Crypto with one coin skips "What do you want to pay with?". Before You Swap asks only
for the agreements of providers that Swap can use here (`SwapView.neededAgreements`; each kept on its own,
`kachat_swap_agreements_v1_<changenow|trestly>_<account>`; the older key counts as both).

kUSDT, Trestly and the debit card buy were removed on 2026-12-07 (Trestly was to close) and brought back on 2026-12-08
(owner: it isn't closing), as they were before.

Back since 2026-11-23 (owner's call; it left for App Review guideline 3.1.5(iii) on 2026-10-01, which
asked for exchange licensing per country): the Wallet tab's Buy and Swap buttons open the card purchases and `SwapView` full screen
(`Views/Tokens/SwapView.swift`, `SwapService`, `SwapModels`, `ChangeNowAPIClient`).
- **Buy and Swap** (owner, 2026-12-01; they replaced Buy and Sell): the Wallet's actions are Send,
  Receive, **Swap** and **Buy** (in its action button since 2026-12-02, where Buy reads "Buy with Debit Card"). Swap and Buy each open first as a full-height sheet like Send's "What are you sending?" (owner, 2026-12-01: `StepChoiceSheet` in SendKaspaComponents.swift: step header, big question, choices, Cancel pinned at the bottom); a choice slides its screen in within the same sheet, as Send's steps do (`SwapStartSheet` holds `SwapView(start: .swapKusdt / .swapOther)`, `BuyStartSheet` the card purchases, WalletView.swift). Swap's choices are "Kaspa with kUSDT" ("Swap between Kaspa and kUSDT, right on one of your addresses.") and "Kaspa with Other Cryptos" ("Swap between Kaspa and Bitcoin, Ethereum, USDT and more."). Receive's sheet (`ReceiveSwitcherSheet`, WalletView.swift) first asks "What do you want to receive?" (owner, 2026-12-12; the Fresh Address / Chatting Address pills are gone, and since 2026-12-14 Kaspa asks next, Chatting Address or Fresh Quantum-Resistant Address, `kaspaAddressChoice`; only an account with no spending keys here goes straight to the Chatting Address): Kaspa (a fresh quantum-resistant address, `freshQuantumReceiveSlot`, handed out exactly as shown by `handOutQuantumReceive`, shown at once (reused while unused with no network check until it's handed out, the first one warmed by the Wallet tab), its own pointer `kachat_spending_quantumReceiveIndex_<account>`) or kUSDT (a fresh regular address, `freshReceiveAddress`), or Kaspa Gift (the gift scanner; no longer a button under the QR), then that QR with Back to the choice (`FreshReceivePage`), Done at the bottom; one screen, never scrolling (`\.receiveFitsScreen` on `AddressReceiveView`: no title row, the QR shrinks to the space left, up to 240). Buy's ("What do you want to buy?", `BuyKaspaSheet(showsTitle: false)`) has only Buy Kaspa with
  Debit Card and Buy kUSDT with Debit Card (`DebitCardBuy.kusdtOnlyResume`, `BuyKaspaView(kusdtOnly:)`);
  on testnet it says card buying is mainnet only. Swap's sheet asks "What
  do you want to swap?" and opens `SwapView(start: .swapKusdt / .swapOther)`: **kUSDT** (`SwapMode.kusdt`: "Which address do you want to swap with?",
  `SwapSellFromStep(kusdtSwap:)`, regular addresses only, then KAS ⇄ kUSDT on that address with a
  flip button; Trestly) or **Other Cryptos** (`SwapMode.other`, ChangeNOW: the order with a coin
  picker on either side, `pickCoin`, Kaspa always one side, and the flip button). Other Cryptos'
  Swap button then asks, into Kaspa, "Where should your Kaspa land?" (Fresh Address or Choose an
  Address with balances, `SwapDestinationStep(executes:)`). **Out of Kaspa, From is a row on the order**, under
  the Kaspa (owner, 2026-12-04: `SwapSaleSourceSheet`, nothing picked to start with): Another Wallet, or any of K's
  addresses holding Kaspa, quantum ones too, which brings Available and Max (`SwapService.saleMaxSompi`, after the fee; more
  than it is refused, `saleIsShort`). Swap then makes the exchange at once: from a K address its Review opens by itself over the
  deposit screen (`WithdrawKaspaView(isSwapDeposit:)`), from another wallet the deposit screen has the address and QR code and no
  send, and a refund goes to the Chatting Address. The funding
  cards' Buy sheet keeps Buy Kaspa with Crypto (`SwapView(start: .buy)`).
  Swap's screens have Done at the top right. Buy/Sell History (owner, 2026-12-01; the clock at Wallet's top left since
  2026-12-10, with no count); rows have no trash: Select at
  the top left picks swaps, with Select All and Delete along the bottom (confirmed). A tap opens a swap's
  details, where a finished swap has a big Add to Portfolio first under the swap (owner,
  2026-12-01), "Added to Portfolio" (off) while a portfolio holds it, read from the saved ledger
  (`SwapService.swapKeysInPortfolios`, as the details show), so an entry deleted in Portfolio can
  be added again.
- Earlier (owner, 2026-11-26, now replaced): the Wallet's buttons were Send, Receive,
  **Buy** and **Sell** (Swap is gone; Request Payment and Buy/Sell History are cards in the list
  under them). Buy opens `BuyKaspaSheet`: Buy Kaspa with Crypto, Buy Kaspa with Debit
  Card on mainnet (its order's stage as the subtitle; the Wallet card it replaced is gone, `DebitCardBuy`,
  and the Wallet tab keeps the order followed), and on the Wallet tab Buy kUSDT (owner,
  2026-11-28: `SwapView(start: .buyKusdt)`, the same flow as Sell then kUSDT; a chat's funding
  card's sheet doesn't offer it). Sell goes
  straight in (`SwapView(start:)` as the cover's item). Buy asks "What do you want to pay with?"; Sell
  first asks "Where are you selling from?" (owner, 2026-11-28, gone since 2026-12-04: every
  address holding Kaspa, the Chatting Address and quantum ones too), then "What do you want for your
  Kaspa?" (`SwapCoinChoiceList`: kUSDT, USD Coin and Tether folded by network, the rest; kUSDT only
  from a regular address, the Chatting Address too, never a quantum one (left out with a note); a ChangeNOW
  sale's Send KAS from K sends from the picked address, `sellSourceBySwapId`), then, when buying, "Where should your Kaspa land?" (`SwapDestinationStep`; through ChangeNOW:
  Fresh Address, the default, or Choose an Address from `OwnAddressList`, the Chatting Address
  too, `SwapService.useFreshToAddress` / `useChattingToAddress` / `selectToSpendingAddress`; with
  kUSDT: the Chatting Address or an address holding kUSDT, which pays and receives the Kaspa,
  `setKusdtFrom`; when selling for kUSDT, "Where are you selling from?" (`SwapSellFromStep`, owner
  2026-11-28: every regular address holding Kaspa or kUSDT, hidden ones too, with its KAS and
  kUSDT; the kUSDT lands on it. The Chatting Address is listed last and can be picked (owner,
  2026-11-28: allowed if the person wants it), but the default is the first other address that
  can buy, the Chatting Address only when none can. Funded quantum addresses are listed with
  their tag but can't be picked. The saved balances show at once, the node's replace them).
  Every address chooser lists every address with a balance from the moment it opens
  (`OwnAddressList` too: the saved list first; with `excludeQuantum` a quantum one holding Kaspa
  still shows, not pickable). The order has no Swap From row either way), then the
  order (Buy Kaspa with X / Sell Kaspa for X: You Pay / You Get, either typed; no flip, no coin
  picker, no Receiving KAS At row) and its Buy Kaspa / Sell Kaspa button. A ChangeNOW order
  goes on to `SwapDepositScreen` (Send X to buy Kaspa / to sell it for Y, the QR and deposit
  address, the amount, the tag if needed, Send KAS from K when Kaspa goes in, the status from
  Waiting for payment on, the transaction ID), which checks ChangeNOW every 10 s and turns into
  `SwapCompleteScreen` (Purchase / Sale Complete, Add to Portfolio, Done). A kUSDT order ends on
  `SwapSentScreen` (Order Sent). The debit card option, once its kUSDT arrived, opens straight on
  Buy Kaspa with that kUSDT (`start: .form`). Code names stay Swap.
- Buy/Sell History holds kUSDT swaps too (owner, 2026-11-27): every trade through Trestly's pool
  (Swap's kUSDT or Trestly's site, `TrestlyTrade.recordSwap` → `SwapService.recordKusdtSwap`) is
  a `SwapTransaction` with `provider: "trestly"`, its Kaspa txid as the id, both addresses the
  one it traded from, "finished" (or "sending" until the network accepts it). Its row says
  "Trestly" (ChangeNOW's say "ChangeNOW"); its details show the address, the transaction with View
  in Explorer, and Add to Portfolio (owner, 2026-12-01: every swap's Add to Portfolio is the same two
  steps as a transaction's, `AddToPortfolioSheet` with `SwapService.portfolioCandidate`: which
  portfolio, then the type, amount, price, date and note to check; a dollar swap brings its own
  price when the app counts in dollars, else the day's price); Refresh Status asks the network, never ChangeNOW. Debug
  builds launched with `KACHAT_FAKE_KUSDT_SWAP=1` show a sample one (never saved).
- Swap's history (`kachat_swap_history_<address>`) and agreements are per account and go with it
  (`SwapService.removeAllData`); its choices reset on an account switch, and `TrestlyTrade.run`
  refuses a target that isn't the unlocked key's address (audit 2026-11-24 #5). ChangeNOW's answer
  must match the request (payout address, coins, amount) before its deposit address shows, and the
  deposit card is built from the created exchange (amount, coin, payout address). XRP (`needsMemo`)
  shows ChangeNOW's destination tag (`payinExtraId`) as required, and a payout tag goes as
  `extraId` (audit 2026-11-24 #1, #2, #6).
- First `SwapAgreementsView` ("Before You Swap"), until accepted on this account
  (`kachat_swap_agreements_v1_<address>`; bump `SwapService.agreementsVersion` when the text
  changes): ChangeNOW's and Trestly's, each a third party with its terms and one checkbox; Continue
  needs both.
- The screen is Buy/Sell (You Pay / You Get, no flip, Buy/Sell History, Add to Portfolio; both amounts group thousands as you type, `KaspaAmountEntry.grouped` / `ungrouped`, owner 2026-11-26):
  KAS is always one side. Any other coin goes through ChangeNOW: a deposit address and QR, paid by
  the person; swapped KAS lands on a fresh spending address. Its key is built in:
  `KaChat/Secrets.xcconfig` (gitignored, from `Secrets.xcconfig.example`) fed `ChangeNowAPIKey`
  in Info.plist through Version.xcconfig's `#include?` (the Info.plist entry was removed 2026-12-20 while exchanges are off, so
  no build ships the key: put it back with them); Xcode Cloud writes the file from the
  workflow's secret `CHANGENOW_API_KEY` (`ci_scripts/ci_post_clone.sh`). With no key, ChangeNOW
  coins say "ChangeNOW swaps aren't available in this build."
- kUSDT (first in the coin picker, `SwapCoin.kusdt`) goes through Trestly's pool instead: the quote
  is Trestly's `prepare` (only "You Send" is typed), Swap runs `TrestlyTrade.run` with a minimum 1%
  under the quote, shown in `TrestlyApprovalSheet` (`native`), signed only on Approve, from the
  address picked on the step before the order (never quantum). Once approved, "Sending…" covers
  Swap until the pool answers (`SwapSendingOverlay`, `SwapService.kusdtExecuting`, owner
  2026-11-30: a few seconds of nothing read as a dead tap). `TrestlyTrade` is the one trade path, shared with `TrestlyProvider`: holds,
  requotes, reserved coins and the swap's notification all live there. After a trade K looks the
  kUSDT balances up again on a widening schedule (3 s to about 1.5 min) until a coin from the
  swap shows (`TokenWallet.followTrade`): Trestly lists new coins late, and the poll runs every
  30 s only with Address Activity notifications on (every 5 minutes otherwise), so one look at
  4 s left the balance old.

### Buy Kaspa with Debit Card

Owner, 2026-11-26. The second choice of the Wallet tab's Buy sheet (`BuyKaspaSheet`; the
Wallet card under Your Usernames it started as is gone; mainnet only: Trestly sells by card on
mainnet) opens one flow, `BuyKaspaView`
(`Views/Tokens/BuyKaspaViews.swift`):
1. "Where should your kUSDT land?": Fresh Address (the default, owner 2026-11-26: the next unused
   regular address, `TokenWallet.freshReceiveAddress`, put on Manage Addresses' list only once an
   order to it is paid, so leaving without paying uses nothing up) or Choose an Address (owner,
   2026-11-28: any regular address, the Chatting Address too, `OwnAddressList(excludeQuantum:)`;
   a chat's funding card starts there with the Chatting Address picked).
2. Trestly's buy page, `trestly.io/buy` (`CardBuyBrowserView`, in `TrestlyWebView`). Stripe sells
   USDC on Ethereum into the buyer's own Ethereum wallet. That wallet first signs one EIP-2612
   permit, and Trestly's bridge then deposits the USDC to the Kaspa address as kUSDT (no ETH
   needed; Trestly's gas wallet sends it).
   - The page gets K's Kaspa side for the picked address (`TrestlyProvider`, "Use K" fills the
     field) and K's Ethereum side (`CardBuyEthereumProvider`, `Services/Tokens/CardBuy.swift`),
     announced by EIP-6963 as "K".
   - **K is that Ethereum wallet** (owner's call): `EthereumAccount` derives m/44'/60'/0'/0/0 from
     the account's words and passphrase (the address MetaMask shows for the same words, so a
     refund is never stuck). It's never shown as a wallet.
   - The provider answers accounts, chain (mainnet only) and `eth_signTypedData_v4` for one thing:
     a USDC permit on Ethereum mainnet from that address (`PermitRequest.parse`: exactly
     Permit's types, USDC's pinned contract, owner, value up to $1M, a deadline within a day).
     **Open, for Trestly:** the spender isn't checked. It's the deposit address Trestly's factory
     names for the Kaspa address (`forwarderOf(0, kaspaOwner, maxFee, maxDepositFee)`, which
     Trestly's page checks with an eth_call), and the fee caps aren't in the typed data, so K can't
     recompute it. The sheet shows it in full. Ask Trestly to send the fee caps with the request
     (or an endpoint naming the deposit address) so K can pin it (audit 2026-11-26). It
     shows in `CardBuySignSheet` and is signed only on Approve. Everything else is 4200; K sends no
     Ethereum transaction.
   - Keccak-256, EIP-55 and EIP-712 are in `Utilities/EthereumCrypto.swift`, tested by
     `scripts/test_ethereum_crypto.swift`.
3. Swap: once the kUSDT is in, Swap to Kaspa sets up `SwapView` as kUSDT for KAS from that
   address with what landed (`SwapService.prepareKusdtSell`).

`CardBuyTracker` follows the order once the page saves it. The page script reports its session
from `localStorage` and the URL. The tracker reads Trestly's `/buy-api/order?session=` and the
API's `/deposits/1/<nonce>` (status `minted`): every 8 s with Buy Kaspa open, else on the
foreground beat (started by the Wallet tab's card or Buy Kaspa) until the order is over. It's kept per account
(`kachat_card_buy_v1_<account>`, removed with the account), so the card shows the order's stage
(paid, bridging, arrived, refused, refunded) and offers Swap to Kaspa. An order still on its way
reopens on its page (`/buy?session=`). **Only a paid order is followed** (owner, 2026-11-26): the
page reports its session when the order is made and again when Stripe takes the payment
(`buy.paid:<session>`, the `?session=` address), and Trestly's Stripe status, delivered USDC,
bridge or refund also count. An order not paid is dropped when Buy Kaspa closes (after one last
look) and never shows on the card. Trestly's `"delivered": null` is not a delivery (it read as
Paid before). A paid order is followed for a week at most (`CardBuy.isFollowed`), one poll loop at a
time (a per-loop token, its wait's timer cancelled; audit 2026-11-27 M4), and stops at Log Out
(`CardBuyTracker.signedOut`). A refunded order opens on its page, where it's bridged again (M7). A
permit is refused above the order's amount plus 1% (L2).
**Apple Pay** (owner, 2026-12-02): WebKit turns Apple Pay off in any web view an app injects
scripts into, so Stripe's window on the buy page never offers it in K. The page signs the permit
first, then its `/buy-api/purchase` answer carries the order's hosted Stripe page (`stripePage`,
on crypto.link.com). K's script catches that answer (a `fetch` wrapper, `k_stripePage`) and K
opens the page in `SFSafariViewController` at once (`StripePaymentPage`, https Stripe or Link
hosts only; `StripePaymentSafariView`), where Apple Pay works. The buy page under it follows the
order and moves on once paid, which also closes the Safari view; closed before paying, an Open
Stripe's Payment Page button opens it again (Stripe's window in the page still takes a card).
Needs no change from Trestly. Not yet checked on a phone with Apple Pay.

### Tokens (kUSDT)

Ported from KaPay on 2026-11-19 (KaPay's CLAUDE.md "Tokens (kUSDT)" is the full reference; keep the two in step). Since 2026-11-21 KaChat trades too (all-in-one): Wallet's Swap trades KAS ⇄ kUSDT itself (see "Swap"); Trestly's site inside K (opened from Manage kUSDT's Open Trestly, owner 2026-12-01) connects to one address (`TrestlyProvider`, kusdt-open SPEC section 14); trades are checked and built by Trestly's own pool code (`kusdt-wallet.js`, pinned) in the hidden builder page, which a content rule list keeps off the network except the public Kaspa node WebSockets (`wss://*.kaspa.stream|red|green|blue`); its HTTP goes through `KusdtNetRelay`'s allow-list. Swaps are approved in `TrestlyApprovalSheet`.
- `Services/Tokens/`: `Kusdt` (deployment ids, the pinned KCC20 template `Resources/kusdt-kcc20-template.json` checked by SHA-256, the 112-byte state and its P2SH script), `KusdtBalances` (Trestly's API, each coin believed only once the node holds that outpoint at the recomputed script with kUSDT's covenant id; `Expected` coins a send just made), `KusdtCore` (Trestly's WebAssembly builder in a hidden, offline `WKWebView`, files in `Resources/KusdtCore/` hash-pinned), `KusdtTransfer` (sends of at most 3 coins, KAS for the fee and change coin from the same address, fee from the token's own KAS on a whole send, every output checked before submit; Combine Coins). A send marks itself with `AddressActivityNotifier.markOwnTransaction`, so its KAS change is never "Received KAS".
- `Views/Tokens/`: `TokenWallet` (refresh, Discover, visibility, fresh addresses, pending coins, Received notifications polled on the foreground beat from `MainTabView` (90 s until 2026-11-22; watching only the chatting address and addresses that hold, held or were handed out for kUSDT), titled just "Received 1.00 kUSDT" with no address line, history kept on the phone, cleared with the account), the Wallet tab's Assets (owner, 2026-12-02, `WalletAssetsRow` opening `WalletAssetsView`: `WalletBalanceRow`, `WalletTokenRows`, a row per asset with its logo, total and worth, Kaspa opening Manage Addresses and kUSDT `TokenManageView`), `TokenManageView` / `TokenAddressView` / `TokenAddressVisibilityView`, `TokenSendView` (with Fund This Address), `TokenCombineView`, `SendAssetChooser` (Wallet's Send asks "What are you sending?"), `TokenSupport.swift` (`fittedSheetDetents`, `lowercasedKaspaAddress`, `SwipeUpLabels.transaction`).
- A tapped "Received kUSDT" notification (thread `token-received`) sets `TokenRoute.pending` and opens Manage kUSDT on the Wallet tab; the Notifications list has the `.token` source.
- Tokens live only on the Chatting Address and regular (legacy P2PK) spending addresses, never quantum ones, and never go to a script address. So Receive hands out a fresh REGULAR address (`WalletManager.freshReceiveAddress`, `lowestUnusedRegularAddress`; below), as does Manage kUSDT's Receive (`FreshSlotPurpose.kusdtReceive`; owner 2026-11-28: revealed and watched, but hidden from Manage Addresses while it waits for its first payment, `hideWaitingReceiveAddress`, and back on the list by itself once it holds Kaspa, or kUSDT via Manage kUSDT's list; the kUSDT Receive and card buy addresses too, `revealFreshReceiveAddress`; Generate New Address stays shown), and Manage Addresses' floating + (`FloatingActionMenu`, owner 2026-12-03; a half sheet before) asks Regular Address or Quantum-Protected Address in a panel that says kUSDT can't be sent to or received on a quantum-protected one (its third choice is Hide Empty Used Addresses, owner 2026-12-15: every used address holding no Kaspa, kUSDT or username at once, `hideEmptyUsed`; Kaspa landing on one brings it back) (owner, 2026-11-26: the Address Actions sheet is gone; Address Visibility is its top-right button and pulling down runs Discover Addresses). Each address row's ⋮ has Send to Chatting Address. Every receive screen is `Views/Shared/AddressReceiveView.swift` (QR on white, privacy note, tap anywhere to copy). Every full-screen QR has the same very dark green background (owner, 2026-12-02: `qrScreenBackground()`, `QRScreenStyle.background`, #151913): use it on any new one.
- Manage kUSDT is laid out as Manage Addresses (owner, 2026-11-26): each address on `ManagedAddressCard` (no quantum tag: kUSDT is never on a quantum address) with Copy, Send, Receive and Rename (not the Chatting Address) and Tap to View History; the ⋮ holds Send to Chatting Address, Combine Coins (more than one coin) and Hide, the Chatting Address's only Combine Coins. kUSDT Address Visibility is in its Address Actions pill (owner, 2026-12-25, `addressActions`: Regular Address, Hide Empty Used Addresses, Address Visibility, as Manage Addresses'), laid out as Kaspa's Address Visibility (owner, 2026-12-01: the same rows and pager; on the right a row's kUSDT balance when it holds some, else Used / Unused, never KAS; "…" while Used is checked, as Kaspa's list: every row on screen is checked, and the check runs again when the live list lands, since it carries no `everUsed`; unknown balances blank, never 0), swiping a row left hides it (owner, 2026-12-01, never the Chatting Address), and pulling down runs Discover kUSDT Addresses. `TokenAddressView` shows the full address on its card and has no Send / Receive.
- Each Manage kUSDT row carries Manage Addresses' Used / Unused tag (owner's call, 2026-11-20, as KaPay has it; `TokenManageView.isUsed`): orange Used, green Unused. The Chatting Address is always Used; another address is Used once it holds kUSDT (units or coins), has kUSDT history on this phone (`TokenWallet.activity(of:at:)`), or Manage Addresses knows it as used (a `SpendingAddressEntry` with `everUsed` or a balance: the cached list first, then the live one). No "Checking" state: it shows what's known now.
- Every address Manage kUSDT lists also shows in Manage Addresses (owner's call, 2026-11-20, as KaPay has it). **One way only, never a two-way sync:** an address using kUSDT needs KAS on it (the network fee, and the 1.5 KAS every kUSDT coin carries), so it must always be visible on the Kaspa side; a Kaspa address doesn't need kUSDT, so Manage kUSDT never has to list Kaspa addresses. `TokenWallet.listedSpendingIndices(of:)` is that set. Manage Addresses shows any of them that's hidden again once its list loads (`showKusdtListedAddresses`). Its row ⋮ Hide refuses with a toast. Address Visibility shows them locked and dimmed, and a tap gives the "Shown for kUSDT" alert. Hide All leaves shown only the ones holding kUSDT: it takes every empty address off Manage kUSDT's list too (owner, 2026-11-28), so nothing without a balance lingers. Once one is hidden from Manage kUSDT, it hides here as usual.

**Receive hands out regular addresses again** (owner, 2026-12-08, with kUSDT back; quantum-protected ones on 2026-12-07 only):
`WalletManager.freshReceiveAddress` reuses the Receive pointer while it's an untouched regular slot, else
`lowestUnusedRegularAddress` (a hidden regular slot confirmed unused, else one past the chain's end checked on chain, used
ones passed over and covered hidden); shown or copied it's revealed hidden-until-paid. The quantum pointer of the 2026-12-07
build is retired (never handed out again). No fresh address is handed out twice on either chain (`isFreshIndexTaken`).
Payment Request's Fresh Address stays quantum. Since 2026-12-12 Receive asks first: kUSDT is this regular address, Kaspa a fresh
quantum-resistant one (`freshQuantumReceiveSlot` / `handOutQuantumReceive`, its own pointer, never the retired one).

## Documentation

| File | Description |
|------|-------------|
| `CLAUDE.md` | This file - project overview and guidance for Claude Code |
| `README.md` | Public project overview: what this repository is, with a link to home.kachat.app |
| `MESSAGING.md` | Kasia messaging protocol - encryption, handshakes, message types |
| `POOLS_v2.md` | gRPC node pool architecture - discovery, scoring, failover |
| `PUSH_NOTIFICATIONS.md` | Push notification architecture and rollout notes |
| `KAPOSTS_INDEXER.md` | Handoff/build guide for the KaChat-owned KaPosts indexer (protocol, API compatibility bar, required extensions). The feature is back in the app since 2026-11-21 (phases 3 and 4); this is its server contract |
| `KAPOSTS_REPLIES_FIX.md` | The short server ask: the two read endpoints that make reply threads complete (`get-post`, optionally `get-thread`). Hand this over on its own; `KAPOSTS_INDEXER.md` is the reference behind it. The feature is back in the app since 2026-11-21 (phases 3 and 4); this is its server contract |
| `PUBLIC_CHATS_INDEXER.md` | Handoff/build guide for the KaChat Public Chats indexer (curated room history incl. `chess-arena`, REST spec, push, Docker; code/API keep their `broadcast` identifiers). The feature is back in the app since 2026-11-21 (phases 3 and 4); this is its server contract |
| `TRANSLATION_SERVICE.md` | Handoff/build guide for the KaChat post translation endpoint (server-side translation of KaPosts, cached by txid; replaced the on-device Apple Translation / ML Kit path). The feature is back in the app since 2026-11-21 (phases 3 and 4); this is its server contract |
| `PUSH_EXTENSIONS.md` | Server handoff: remote push for public chats + KaPosts (registration fields, APNs payload specs, routing contracts). The app registers the public chat and KaPosts fields with their real values again since 2026-11-21; §5 (call ringing) is retired since calls left on 2026-11-11 |
| `GROUP_MESSAGES_INDEXER.md` | Server handoff: the batched group-message read (`POST /group-messages/by-blinded-group-ids`) and the `since` reads (`/group-messages/since`, `/group-control/since`) the app polls for live group traffic while open; both fall back to the older paths (per-member GETs, the block stream) on an indexer without them |
| `ARCADE.md` | The arcade (Snake, 2048, Blocks): the `#kplay-arcade` stamp, SplitMix64 and both games' exact rules with test vectors (the indexer replays every stamp), the `/arcade/leaderboard` endpoint and `kachatarcade://` challenges |
| `ONLINE_CHESS.md` | Online Chess (5.1): public 1v1 and 8-player knockout tournaments in Arcade > Chess, every move a transaction in the `chess-arena` room, no referee (deterministic rules in `ChessTournamentEngine`), chain-time clocks with allowances; leaderboard handoff for the indexer. The feature is back in the app since 2026-11-21 (phases 3 and 4); this is its server contract |
| `KACHAT_APP_LINKS.md` | Share links: every shared link is `https://share.kdigitalfreedom.app/...` since 2026-12-04 (owner; `kachat.app` before, still opened). The live site is the `links/` folder of the `KaChat-Home-Website` repo, not `web_site/server/`. Previews everywhere, Universal/App Links into the app, download buttons without it |
| `STATS_INDEXER.md` | Server handoff: `GET /stats`, the per-category transaction counts (messages, payments, groups, public chats, KaPosts, chess...) behind KaChat Stats. The iPhone screen left 2026-10-24, came back 2026-11-21 and left again 2026-11-25 for the Explorer's K Activity card, which will read this endpoint; home.kachat.app reads it too |
| `STATS_WINDOWS_FIX.md` | The short server ask: 24h/7d windows for the six chat-side `/stats` categories (messages, handshakes, payments, groups, self-stash), which today send `total` only. Hand this over on its own; `STATS_INDEXER.md` is the contract behind it |
| `KACHAT_NAMES.md` | Design of `.kachat` names on Kaspa covenants: gap registry (uniqueness), commit-wait-register, name UTXO with trustless list/buy, offers, address-keyed profiles, indexer + app work, phased plan |
| `INDEXER_HANDOFF.md` | The queue of indexer work from iPhone changes: the iPhone session writes what the indexer needs to support an app change, and the indexer session works the Open items when the owner says "check iOS". Each item is also pushed as a `docs/<TOPIC>.md` to the indexer repo (`../K-Digital-Freedom-Indexer`, listed in its `docs/HANDOFF.md`), because that session reads its own repo. This session pushes docs there, never code |
| `KACHAT_NAMES_INDEXER.md` | Indexer handoff: (A) run a testnet-10 instance of the whole indexer for the app's Testnet mode; (B-E) the `names` module - following the covenant registry from spends, offer payload markers, status/expiry, address profiles (`kchat:1:profile:`), the names/market/identity API and name push events |
| `NEXTCLOUD_SYNC.md` | The shared contract for Nextcloud Automatic Sync (iOS has none since 5.6, 2026-12-19): contacts only on iOS from 2026-11-05 (`kachat-contacts.json`); for Android, Desktop and the extension until they move, one `kachat-backup.json` overwritten in place (never extra files), folder discovery, read-merge-write, merge rules (chats, groups, Address Book, portfolios - the wallet app's, passed through here), timings, error handling, per-client conformance |
| `DETERMINISTIC_ALIASES.md` | Deterministic alias derivation (shipped protocol - see `Utilities/DeterministicAlias.swift`): algorithm, migration notes, legacy-alias compatibility |
| `NO_HANDSHAKE_MESSAGING.md` | No-handshake 1:1 chats (5.2): the inbox tag on a first message, Message Requests, private chats, the indexer handoff and porting notes |
| `KASSHI_INTEGRATION.md` | For the Kasshi team (kasshi.io): signing in and paying with K inside K's built-in browser through the same `window.kachat` provider as the K browser extension (which Kasshi already supports); K's side is built (`KaChatSiteWallet`) except the `kachat.app/open?url=` link |
| `TRESTLY_QUANTUM_ADDRESSES.md` | For Trestly: the request to support kUSDT on quantum-resistant (KIP-22, P2SH) addresses: the KCC-2 `0x03` owner rule, the API, `kusdt-wallet.js`, results to a fresh owner, the pool, test vectors. Until then K never puts kUSDT on a quantum address |
| `TRESTLY_APPLE_PAY.md` | For Trestly: K opens each card order's hosted Stripe page (`stripePage` in the `purchase` answer) in Apple's Safari view so Apple Pay shows; asks only that they keep sending it. Google Pay isn't offered in iOS web views |
| `INVITES.md` | Invites: username owners make links that a shared pot pays for (one a week, up to 5 saved), 0.2 KAS for someone new. The rules, the numbers, why the pot stays small, and what it was tried against |
| `QUANTUM_SAFE_CHATS.md` | The design: hybrid post-quantum (X-Wing, ML-DSA-65) private chats against harvest-now-decrypt-later, with seed-derived self-sealing, per-conversation setup, UI and rollout. Built for 1:1 chats on `pq-k` (groups not yet); what was built and each platform's reader list are in `QUANTUM_SAFE_CHATS_BUILD.md` |

Historical plan/design documents were removed from the repo in the 4.0 hygiene pass; shipped code is the source of truth for those features.

