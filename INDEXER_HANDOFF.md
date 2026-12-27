# Indexer hand-off from the iPhone app

The iPhone (Apple) session does not change kachat-indexer. Anything the indexer needs because of
an iPhone change is written here, and the indexer session picks it up when the owner says
"check iOS".

**For the indexer session:** work through the **Open** items in order. When one is done, move it
to **Done** with your kachat-indexer commit, and keep the app-side contract as written. If a
contract can't be met as written, say so to the owner rather than changing the app's side.

**For the iPhone session:** add an item for every app change that needs the indexer to store,
serve or check something new, or to change how it does. Say what the app sends and expects
(endpoint, request, response, rules) and which KaChat commit and spec file it comes from, so the
item stands on its own.

**And push it to the indexer repo** (owner, 2026-11-24): the indexer session reads its own repo,
`KaspaSilver/K-Digital-Freedom-Indexer` (the K folder's `K-Digital-Freedom-Indexer`). Each item
also goes there as its own `docs/<TOPIC>.md` ("For / From / Status", what to build), listed in
`docs/HANDOFF.md`'s top note; commit and push docs only, never code. The three below are there
(6ac6f08): `KPLAY_ARCADE_LEADERBOARD.md`, `ROOM_MENTION_PUSHES.md`, `K_NOTIFICATION_SWITCHES.md`.

## Open

- **2026-12-26 - Don't send pushes K would only hide.** iOS doesn't let K's extension drop a push (Apple's filtering entitlement, not
  granted): one K empties shows the server's own text. K now shows a silent "K / Quiet update" in its place, so nothing leaks, but the row
  is still there. Two new registration lists, `blocked_senders` and `silent_senders`, so the server leaves out 1:1 pushes and group invites
  from people K keeps silent. **K doesn't send them yet: build that once the server takes them.** `gift_opened` for a take-back must keep
  coming (K says "returned" / "canceled"), and 1:1 reactions and edits are encrypted, so only K can tell them. In the indexer repo as
  `docs/SILENT_SENDERS.md` (ca954ea).
- **2026-12-25 - Blocks in Arcade (K 5.6.1).** `BlocksEngine` in `ArcadeEngines.swift`. A third arcade game: check
  `"game":"blocks"` stamps in `#kplay-arcade` by replaying them (ARCADE.md §4b: the pieces, the order they come in, the
  score, how `m` is written, a test vector) and serve `GET /arcade/leaderboard?game=blocks`. Until then K shows only the
  player's own scores for it. In the indexer repo as `docs/ARCADE_BLOCKS.md` (b75db5c).
- **2026-12-25 - Two push texts.** K's extension words both itself, but iOS shows the push as sent whenever the extension
  can't run or says nothing. (1) Posts pushes: title "Posts", never "KaPosts" or "KaPost" (owner: no KaPost wording
  anywhere). (2) `gift_opened`: the push goes out when the giver takes a gift back too, so its own text can't say it was
  opened: title "K", body "There's news about one of your links.". In the indexer repo as `docs/PUSH_TEXTS_5_6_1.md`
  (b75db5c).
- **2026-12-14 - Push when Kaspa leaves a vault.** `WaitingPeriodManager.pushAddresses` (each vault's current address and
  the next), `PushNotificationManager` (`vault_addresses` on register and update), the extension's `vault_spent` branch. A
  `vault_spent` push (`tx_id`, `address`) when an accepted transaction spends a registered vault address, with **no
  self-send filter** (a thief's withdrawal must never be filtered out). K 5.6's Vault: a separate Recovery Phrase cancels
  withdrawals while they wait, so the owner must hear at once. K also checks on every open. In the indexer repo as
  `docs/VAULT_SPENT_PUSH.md` (not committed there yet).
- **2026-12-05 - Push when someone asks for a gift.** `GiftRequestManager` (the pot address once it held Kaspa),
  `PushNotificationManager` (`gift_request_pots` on register and update), the extension's `gift_request` branch. A
  `gift_request` push (`tx_id`, `address`) when an accepted transaction spends a registered pot with the `ask` tag
  (`04030e3147`) and a `kchat:1:giftask:` payload. In the indexer repo as `docs/GIFT_REQUEST_PUSH.md` (55816f7).
  **Changed 2026-12-07:** the pot is now up to five coins, so up to five pushes per pot every ten minutes, not one
  (audit 2026-12-07 M9; the doc's Rules updated, not yet committed there).
- **2026-12-05 - Push when a Kaspa gift or invite is opened.** `GiftLinkWatch`, `PushNotificationManager`
  (`gift_addresses` on register and update), the extension's `describeGiftOpened`. A `gift_opened` push when a
  device's waiting link address is spent: `tx_id`, `address`, `taken`, `outputs`. The owner's only exception to
  gifts and invites having no indexer part. In the indexer repo as `docs/GIFT_OPENED_PUSH.md` (10f4316).
- **2026-12-02 - Room messages kept for good.** `PublicChatStore.pruneExpiredMessages`,
  `PublicChatService.loadOlderMessages`. K no longer removes room messages for their age, and Load
  earlier messages pages past 30 days with `GET /get-broadcasts?channel=&limit=200&before=`. The
  indexer still deletes `kachat_broadcasts` and `kachat_room_deletes` rows older than
  `--broadcast-retention-days 30`, hourly: stop that (0 = never, in `run-processor.sh` too). In the
  indexer repo as `docs/ROOM_HISTORY_FOREVER.md`. Deploy soon: each day without it deletes a day.
- **2026-12-01 - `/metrics` answers 502.** Every other endpoint answers 200, but `/metrics`, the
  apps' liveness check, returns 502, so Connection Status read Degraded and an outage couldn't end
  through that check. Fix the route to answer 200 again. K iOS now falls back to `/stats` and
  `/broadcast-channels` (`KasiaAPIClient.probeIndexer`). In the indexer repo as
  `docs/METRICS_502.md` (65b4457).
- **2026-12-01 - Scheduled post edits.** `KaPostsView.saveScheduledEdit`,
  `KaPostsAPIClient.buildScheduledPost(reusing:replacing:)`. K edits a scheduled post by
  cancelling it and scheduling a new version on the same coins. Two `scheduled.rs` changes:
  `schedule-post` answers 409 `ALREADY_FINISHED` for a txId whose row is already cancelled,
  failed or submitted (today `ON CONFLICT DO NOTHING` says "scheduled"); and the tick claims a
  row (`submitting`) before relaying it, so a cancel after the relay answers `NOT_FOUND`, not
  `cancelled`. In the indexer repo as `docs/SCHEDULED_POST_EDITS.md`.

- **2026-12-01 - Username fees over 30 days.** `KachatFeeStatsView`, `KachatNamesRegistry.feeStats`
  (Usernames > the stats button: 7 days, 30 days, all time). K reads `fees.last7d` and
  `fees.total` from `GET /names/activity/stats`; add `fees.last30d` (sompi string, the same sum as
  `last7d` over 30 days). Until then K adds up the registry prices of the last 30 days'
  `/names/activity` events (network fees left out). In the indexer repo as
  `docs/NAMES_FEES_30D.md`.

- **2026-11-25 - A room message's sender deletes it for everyone.** Not yet committed here;
  `MessageDeleteCodec`, `PublicChatService.deletePublicChatMessage` / `applyIncomingDeletes`. A
  room message `{"type":"delete","targetTxId":...}` from the target's own sender: the indexer
  removes the target with its reactions and edits (holding a delete that arrives first), keeps the
  delete row, and sends no push for it. In the indexer repo as `docs/ROOM_MESSAGE_DELETES.md`
  (8423625, 5feccd6: no deletes in the machinery rooms).

- **2026-11-25 - One Received push per block found.** `emit_funds_received` pushes every
  transaction of every block on sighting, coinbase included; each block merging a miner's block
  carries its own coinbase paying them, so one block found pings once per merging block. Push
  coinbase only on acceptance (better: every tx on acceptance). App side done (catch-up skips
  `is_accepted == false`). In the indexer repo as `docs/RECEIVED_PUSH_COINBASE.md`.

- **2026-11-25 - K Explorer: K Activity and network fees.** Not yet committed here;
  `Views/Explorer/ExplorerAPI.swift` (`ExplorerKStats`). The Explorer's K Activity card (24 Hours, 7 Days
  and All Time only, owner) reads `/stats` today and leaves out what isn't served. Asked for:
  `GET /stats/activity?period=day|week|all` with `categories`, `previous` (the window before) and
  `series` (hourly/daily/monthly), read as soon as it's served. Trimmed the same day (owner: the
  indexer tracks only what nobody else serves): fees come from Kaspalytics, so `/network/fees`,
  the fee ingest changes, `last30d`, `activeAddresses`, `feesSompi` and new categories to index
  are no longer asked for. In the indexer repo as `docs/EXPLORER_STATS.md` (98207df).

- **2026-11-25 - #kachat-bugs is now #report-bugs.** Not yet committed here;
  `PublicChatService.featuredChannels` / `retiredChannels`. K lists `report-bugs` as a default
  room and moves accounts off `kachat-bugs` (bell, pin, on/off carried over). The indexer: add
  `report-bugs` to `k_vars['broadcast_channels']` in the panel now (re-read every 15 s), and to the
  three `DEFAULT_BROADCAST_CHANNELS` copies; keep `kachat-bugs` tracked until the other clients
  move. In the indexer repo as `docs/REPORT_BUGS_ROOM.md`.
  Update the same day: K no longer moves anyone off `kachat-bugs` (`retiredChannels` is empty);
  it's an ordinary room under More Rooms, so **keep tracking `kachat-bugs`** in
  `broadcast_channels` for good.

- **2026-11-23 - KaPlay arcade boards (Snake, 2048).** Committed (518fdc8c);
  spec ARCADE.md. The app stamps every finished game as a plaintext broadcast in the hidden room
  `#kplay-arcade` (ARCADE.md §1) and reads the boards from
  `GET /arcade/leaderboard?game=snake|2048&period=month|all&limit=100` (§5). The indexer:
  1. follows `#kplay-arcade` broadcasts as it does `#chess-bots` (sender = the player);
  2. replays each stamp with the rules in §2-§4 and keeps only those whose replay reaches the
     stamped `score` (one per game id `g`); the test vectors in §2-§4 must pass;
  3. serves the endpoint: per address its best checked score in the period (`month` = the UTC
     calendar month as the chess boards count it, `all` = since the chess fresh-start cutoff),
     highest first, earlier stamp on a tie, with `games` (checked stamps in the period), `since`
     and each row's `at` (block time, ms) and `tx`.
  Until it is served, the app shows each player's own stamped scores only.

- **2026-11-24 - Push for @username mentions in public chats.** People can now be @'d by their .kachat username in public chats (rooms), as plain
  text in the message: `@alice` or `@alice.kachat` (any case) after the start of the text, a space
  or an opening bracket or quote, `a-z 0-9 -`, 1-32 characters, the ending optional; the token ends
  at the next character outside `a-z 0-9 -`. Rooms only push to people whose bell is on for that
  room, so a mention in any other room reaches nobody while their app is closed. The indexer:
  1. for each new room message (not the hidden `chess-arena`, `chess-bots`, `kplay-arcade` rooms,
     not edits or reactions), finds the @tokens, looks each name up in the names registry (the
     address its owner set, as `/identity` and profiles answer) and drops names that aren't
     registered and the sender's own;
  2. pushes each mentioned address that has a registered device, once per message, whether or not
     its bell is on for the room: the room push as today (`type` the room's, thread
     `broadcast:<room>`), with `mention: true` and `sender` (the sender's address) in the
     payload so the extension can say "mentioned you in #room". Skip it when the sender is in the
     device's `hidden_broadcast_senders` (any room's list, or the global one). Since 2026-11-24 the
     extension silences room pushes for rooms whose bell is off unless `mention` is true, and
     every new download starts with all rooms silenced, so this push is the only way a mention in
     a room reaches someone whose app is closed.
  The app already outlines messages that @ the reader and banners while open; this is only the
  closed-app push. KaPost mentions need nothing new (the signed `mentions` array already drives
  the `mention` notification).

- **2026-11-24 - Notification switches the registration now carries.** Since the iPhone's
  notifications audit, register and update send `notify_sound` (Settings > Notifications > Play
  sound; false = silent pushes, `silent_tokens`) and `kaposts_notify_mentions` (Settings > KaPost >
  Mentions). Both are already in `PushRegisterPayload` / `PushUpdatePayload`; please confirm that
  `notify_sound` = false also covers `address_activity` and `name_event` pushes (they carry no
  mutable-content, so the app can't quiet them) and that `kaposts_notify_mentions` = false skips
  the KaPost `mention` push. A device with no chats now registers with only `primary_address` and
  `watch_only_addresses` (Received KAS and .kachat), which `register` already accepts.
  Also please send `address_activity` pushes with `mutable-content: 1` (push.rs builds them with
  `mutable_content: None`): the app's push extension then records them (so K doesn't announce the
  same receive again when it opens) and applies the device's switches (Push Notifications off,
  Play sound off) while the app is closed.

- **2026-12-03 - Push registration limits (K audit 2026-12-03 M14, M15).** `validate_registration_limits`
  (push.rs) refuses a whole registration over 256 watched addresses, 256 blinded group ids or 256
  aliases, so someone in about six full groups (50 members each, one id per member) got no pushes of
  any kind. K now sends only its most recent 256 of each, and picks its own 200
  `watch_only_addresses`. Please raise the group id limit (50 members x 40 groups = 2,000 would do),
  and the watch-only one to 1,000, and cut a list that's still too long instead of refusing it. K's own
  caps come off once that's live.

- **2026-12-03 - Who sent a public chat message, in every room push.** K's notifications now show the sender's picture and name. Room pushes
  carry `sender` (the sender's address) only when they @ someone (`broadcast_push`'s `mention_sender`, push.rs), so an ordinary room message
  still shows K's icon and a short address. Please send `sender` in every room push, APNs and the FCM data mirror both; `mention: true` stays
  for mentions alone. Nothing else changes, and older apps ignore it. In the indexer repo: docs/ROOM_PUSH_SENDER.md.

## Done

- **2026-10-22 - Chess leaderboard periods (This month / All time).** KaChat 77d6038,
  ONLINE_CHESS.md §6. `GET /chess/leaderboard` and `/chess/player` take `period=month|all`, the
  response carries `period` and `since`, and both boards count from the fresh-start cutoff
  `1792647960000`. Done in kachat-indexer eaae9d2, before this file existed.
