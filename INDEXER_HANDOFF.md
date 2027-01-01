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
`docs/HANDOFF.md`'s top note; commit and push docs only, never code.

## Open

Nothing (2027-01-01).

## Waiting on the iPhone

The indexer has built its side; K hasn't (owner, 2027-01-01: not now).

- **Silent senders.** K doesn't send `blocked_senders` and `silent_senders` with its push registration yet, so people it keeps
  silent still leave a "K / Quiet update". Names and rules: the indexer repo's `docs/SILENT_SENDERS.md` (e165e73).
- **Registration caps.** K still sends its most recent 256 chats, group ids and aliases, and 200 Received KAS addresses. The indexer
  takes more and cuts instead of refusing: `docs/PUSH_REGISTRATION_LIMITS.md` (9f07234).

## Done

Each one's contract and what was built are in the indexer repo's `docs/<TOPIC>.md`. Full text as it was asked: this file's history.

- 2026-12-26 - Pushes K would only hide (the indexer's side): `SILENT_SENDERS.md` (e165e73)
- 2026-12-25 - Blocks leaderboard: `ARCADE_BLOCKS.md` (f152536)
- 2026-12-25 - Two push texts: `PUSH_TEXTS_5_6_1.md` (f152536)
- 2026-12-14 - Push when Kaspa leaves a vault: `VAULT_SPENT_PUSH.md` (f33a7f7)
- 2026-12-05 - Push when someone asks for a gift: `GIFT_REQUEST_PUSH.md` (f8f7844, a7cf9b6)
- 2026-12-05 - Push when a gift or invite is opened: `GIFT_OPENED_PUSH.md` (51ddc7e)
- 2026-12-03 - Push registration limits (the indexer's side): `PUSH_REGISTRATION_LIMITS.md` (9f07234)
- 2026-12-03 - Who sent a public chat message, in every room push: `ROOM_PUSH_SENDER.md` (0983e96)
- 2026-12-02 - Room messages kept for good: `ROOM_HISTORY_FOREVER.md` (f01724b)
- 2026-12-01 - `/metrics` answered 502: `METRICS_502.md` (8fdd6d5)
- 2026-12-01 - Scheduled post edits: `SCHEDULED_POST_EDITS.md` (99aa562)
- 2026-12-01 - Username fees over 30 days: `NAMES_FEES_30D.md`
- 2026-11-25 - A room message's sender deletes it for everyone: `ROOM_MESSAGE_DELETES.md` (0816402)
- 2026-11-25 - One Received push per block found (coinbase only; ordinary payments still push on sighting): `RECEIVED_PUSH_COINBASE.md`
- 2026-11-25 - K Activity counts for the Explorer: `EXPLORER_STATS.md`
- 2026-11-25 - #report-bugs tracked: `REPORT_BUGS_ROOM.md`
- 2026-11-24 - Push for @username mentions in public chats: `ROOM_MENTION_PUSHES.md`
- 2026-11-24 - Notification switches the registration carries: `K_NOTIFICATION_SWITCHES.md`
- 2026-11-23 - Arcade boards (Snake, 2048): `KPLAY_ARCADE_LEADERBOARD.md`
- **2026-10-22 - Chess leaderboard periods (This month / All time).** KaChat 77d6038,
  ONLINE_CHESS.md §6. `GET /chess/leaderboard` and `/chess/player` take `period=month|all`, the
  response carries `period` and `since`, and both boards count from the fresh-start cutoff
  `1792647960000`. Done in kachat-indexer eaae9d2, before this file existed.
