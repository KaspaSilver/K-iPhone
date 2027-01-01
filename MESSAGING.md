# Kasia Messaging Protocol

This document explains how messaging, payments, and handshakes work in Kasia on the Kaspa blockchain.

## Core Concepts

### Self-Stash Pattern (Contextual Messages)

Messages in Kasia are NOT sent as direct transfers to recipients. Instead, they use a **self-stash** pattern:

1. **Sender creates a transaction spending their own UTXOs**
2. **Output goes back to the sender's own address** (self-spend)
3. **Message payload is embedded in the transaction**
4. **Recipient monitors sender's address** via UTXO subscriptions

This pattern allows:
- Zero-cost messaging (only transaction fee, no transfer)
- Messages are stored on the sender's "stash" (their address history)
- Recipients can't be spammed (they choose who to subscribe to)

### UTXO Subscriptions

The app subscribes to UTXO changes for:
- **Our own address**: Detect incoming payments and handshakes
- **All contacts' addresses**: Detect when they send messages (self-stash)

When a UTXO notification arrives, we know:
- **Which address** the UTXO is for
- **Transaction ID**
- **Amount**
- **Whether UTXOs were added or removed**

## Transaction Types

### 1. Contextual Messages (Self-Stash)

**Direction**: Sender's address → Sender's address (self-spend)

**Payload format**: `kchat:1:comm:<alias>:<base64_encrypted_message>` (legacy root `ciph_msg:1:comm:` still accepted on read)

**Reading back your own sends**: a contextual message or payment memo is sealed to the recipient,
and the sender's seed can open it again. The sender makes the ECIES ephemeral private key
`e = HKDF-SHA256(ikm = chatting private key, salt = the message's 12-byte nonce, info = "kachat-sent-message-v1", 32 bytes)`
instead of random. On another device with the same seed: read the nonce from the message, work out
`e`, check its public key equals the message's ephemeral public key (a mismatch means an older or
another client's message, which can't be read), then ECDH `e` with the recipient's public key
(`02 || x-only`, from their address) and open the sealed box as usual. Nothing on the wire changes
and receivers do nothing different, so clients without this still read these messages; only their
own sends stay unrecoverable until they adopt it. Sends from before this used a random key and
can't be recovered.

**First contact**: the sender's first message to someone who has never written to them is
`kchat:1:dm:<inboxTag>:<alias>:<base64_encrypted_message>` instead - a `comm` message plus the
recipient's inbox tag, so the recipient's app can find it (no handshake needed).
`inboxTag = lowercase hex of the first 16 bytes of SHA-256(UTF-8("kachat-inbox:v1:" + recipient))`,
`recipient` being the full lowercased address with its prefix. Readers normalise it to `comm` by
dropping the tag; everything after the tag is identical. Only that one message carries the tag.
Full rules (when to tag, the indexer's inbox endpoint, Message Requests):
`NO_HANDSHAKE_MESSAGING.md`.

**Flow**:
```
1. Alice wants to send message to Bob
2. Alice creates TX spending her UTXOs
3. Output goes back to Alice's address (minus fee)
4. Payload contains encrypted message for Bob
5. Bob subscribes to Alice's address
6. Bob receives UTXO notification: "Alice's address has new UTXO"
7. Bob fetches TX payload (via mempool RPC or REST API)
8. Bob decrypts and checks if message is for him
```

**UTXO Notification contains**:
- `address`: Sender's address (Alice)
- `transactionId`: TX ID to fetch payload
- `amount`: Self-stash amount

**What we DON'T need from REST API**:
- Sender address (we know from subscribed address)
- Just need the **payload** for decryption

### 2. Payments

**Direction**: Sender's address → Recipient's address

**Payload format**: `kchat:1:pay:<encrypted_memo>` (optional memo; legacy root `ciph_msg:1:pay:` still accepted on read)

**Flow**:
```
1. Alice sends KAS to Bob's address
2. Bob receives UTXO notification for HIS address
3. Bob sees incoming funds immediately
4. Bob needs to resolve TX to find sender (Alice)
```

**UTXO Notification contains**:
- `address`: Bob's address (our address)
- `transactionId`: TX ID
- `amount`: Payment amount

**What we NEED from REST API**:
- **Sender address** (not in UTXO notification for incoming payments)
- Payload (if any memo attached)

### 3. Handshakes

**Direction**: Sender's address → Recipient's address (payment-style)

**Payload format**: `kchat:1:handshake:<encrypted_handshake_data>` (legacy root `ciph_msg:1:handshake:` still accepted on read)

Handshakes are structurally similar to payments but carry encrypted public key exchange data in the payload. They establish the shared secret for future encrypted messaging.

**Flow**:
```
1. Alice wants to start conversation with Bob
2. Alice sends ~0.2 KAS to Bob's address with handshake payload
3. Bob receives UTXO notification for his address
4. Bob resolves TX to get sender and payload
5. Bob decrypts handshake to extract Alice's public key
6. Bob can now decrypt Alice's messages
7. Bob sends reciprocal handshake to complete key exchange
```

**What we NEED from REST API**:
- **Sender address** (critical for key exchange)
- **Payload** (encrypted handshake data)

### 4. Saved-handshake notes (contact recovery)

**Direction**: your address → your own address (fee only; the partner is not in the transaction)

**Payload format**: `kchat:1:self_stash:saved_handshake:<encrypted to your own key>`

How a freshly imported seed finds its chats again: the indexer serves these by owner
(`/self-stash/by-owner`, scope `saved_handshake`) and `fetchSavedHandshakes` decrypts each one.
Two shapes:

- **Handshake note** (`"type": "handshake"`), written with every handshake: `alias`,
  `theirAlias`, `partnerAddress`, `isResponse`.
- **Contact note** (`"type": "contact"`, 5.1), for a chat that never had a handshake
  (deterministic aliases): `partnerAddress` / `recipientAddress` only, no alias fields. Without
  it such a chat is invisible to a fresh import - its messages carry aliases derived from both
  keys, and an alias cannot be turned back into an address. The reader derives the
  deterministic pair from the address (`ensureRoutingState`) and fetches the chat.

iOS writes a contact note once per contact, after your first sent message in a chat with no
handshake (`ChatService.ensureContactStash`), and backfills old chats you have sent in after
each complete read-back (`backfillContactStashes`) - never before one, so it never duplicates a
note already on chain. The indexer sees only ciphertext under your address. Other platforms:
read a note with no alias as "derive the deterministic pair for this address", and write the
same note under the same rules.

## Message Resolution Flow

### For Self-Stash Messages (Fast Path)

```
UTXO Notification: Contact's address has new UTXO
                          ↓
            We know sender = subscribed address
                          ↓
    ┌─────────────────────┴─────────────────────┐
    ↓                                           ↓
Mempool RPC                              REST API
(immediate)                           (1.5s delay)
    ↓                                           ↓
Get TX payload                         Get TX payload
    ↓                                           ↓
    └─────────────→ First wins ←────────────────┘
                          ↓
              Decrypt & verify message
                          ↓
              Display in conversation
```

**Key insight**: For self-stash messages, the mempool gives the **payload** first. The subscription only suggests the sender: anyone can seal a message under a contact's public alias and pay dust to the contact's address, so the message is shown only once the signatures on the transaction's inputs prove the contact sent it (`provenSender`, read from the REST API, a couple of seconds). Until then it falls back to the indexer, which files messages by the transaction's sender.

### For Payments/Handshakes (Requires REST)

```
UTXO Notification: Our address has new UTXO
                          ↓
        Sender unknown (only our address in notification)
                          ↓
               REST API required
                          ↓
        Resolve TX inputs to find sender
                          ↓
    ┌─────────────────────┴─────────────────────┐
    ↓                                           ↓
Has handshake payload?                   Regular payment
    ↓                                           ↓
Process as handshake                  Show in conversation
```

### Checking a received payment read from the REST API

A received payment read from the Kaspa REST API is shown only after its signatures check out,
so a lying or broken API can't put a payment in a contact's chat. The rules, the same on every
client (audits AND-042, XP-033, IOS-091, IOS-092):

1. **Rebuild the transaction from the REST fields**, every input included (the signature hash
   commits to all outpoints and sequences), version 0 or 1 (v1: no sig-op counts; outputs carry
   their covenant). An input the API left unresolved gets its spent output's address and amount
   from `GET /transactions/<previous_outpoint_hash>` (output `index`, read safely - a bad index
   is ignored, never a crash).
2. **Each standard key-address (P2PK Schnorr) input must carry a well-formed signature:** push
   65 bytes, a 64-byte signature and a sighash type. A blank, short or differently pushed
   signature script cannot be on chain and counts as a failure. A sighash type other than
   SIGHASH_ALL can't be checked: no answer. Other inputs (P2SH covenant spends, ECDSA) are not
   checked here.
3. **Verdict.** All checked signatures valid: show it, under a sender taken **only from an input
   whose signature was actually verified** - the first verified input that isn't ours. Never the
   first input overall: a skipped ECDSA or covenant-shaped input can be listed first by a forger
   who signs a second input of their own (IOS-094). Valid, but no verified input names a sender
   other than us: treat it as no answer (step 4). A failure: forged (dropped) **only if the
   REST fields rebuild the claimed transaction id** (v0: blake2b "TransactionID"; v1:
   TransactionV1Id over PayloadDigest and TransactionRest), because then the API described the
   transaction completely. If they don't, a field the signature covers is missing (the REST API
   returns no lock time or sequences) and there is no answer.
4. **No answer: two sources.** Our node proves the coins: it must list unspent coins from that
   txid paying our address exactly the amount. The node can't say WHO paid, so the sender comes
   from a second source the REST server can't speak for: the KaChat indexer's
   `GET /payments/by-receiver` row for that txid (read by the indexer from its own node). If the
   REST answer names a sender too, it must equal the indexer's. Only when the node AND the
   indexer agree is the payment shown, under the indexer's sender and without a memo (the
   payload is part of what could not be checked); such a node-confirmed payment may never
   replace a message already on file for that txid that we sent (IOS-096). Otherwise hold it:
   every held txid is due on every payment sync (on the first history page or not), re-read by
   id and checked again, for up to 7 days.

## Payload Encryption

### Contextual Messages

Uses ECIES (Elliptic Curve Integrated Encryption Scheme, see `KasiaCipher`):
1. Generate ephemeral key pair
2. ECDH (secp256k1) with recipient's public key → shared secret
3. Derive encryption key from shared secret via HKDF-SHA256
4. ChaCha20-Poly1305 encrypt the message
5. Output: `ephemeral_pubkey || nonce || ciphertext || tag`

### Photos and voice notes: the binary media frame

Since KaChat iOS 5.2.2 (2026-10-22) a 1:1 photo or voice note is NOT encrypted as its
media-file JSON text. That JSON carried the file as a base64 data URL, and the whole ciphertext
was base64'd again into the payload - about 40% of the bytes on chain were encoding. The
plaintext handed to the cipher is now a binary frame holding the raw file bytes:

```
0xFF 0x4B 0x43 0x4D 0x01            magic: 0xFF "KCM" version 1
u32, big-endian                     length of the header JSON in bytes
header JSON (UTF-8)                 {"mimeType":"image/jpeg","name":"photo.jpg","size":20072}
raw file bytes                      the JPEG / WebM-Opus exactly, no base64
```

- Applies to the media-file JSON (`{"type":"file",...,"content":"data:<mime>;base64,..."}`)
  of `image/*` and `audio/*` types only. Every other message stays UTF-8 text.
- Groups: voice notes since 2026-11-11 and photos since then too, as the `gcomm` plaintext
  ("In group chats" below).
- The payload around it is unchanged: `kchat:1:comm:<alias>:<base64(encrypted)>` (or the `dm`
  form), so indexers and push need no change.
- Reading: decrypt to BYTES first. If they start with the magic, rebuild the media-file JSON:
  `{"type":"file","name":"<name>","size":<raw byte count>,"mimeType":"<mime>","content":
  "data:<mime>;base64,<base64 of raw>"}`, and treat it exactly as the text form from then on.
  Otherwise decode UTF-8 as before. 0xFF never begins UTF-8, so the two never collide.
- Sizes (iOS): a photo's size is chosen at send time (High, Medium or Low, up to 1, 0.5 or
  0.1 KAS), and one bigger than a transaction goes as several messages ("Photos: quality tiers
  and multi-part photos" below). A voice note is up to
  14.5 s / 31 KB per message: 16 kbps CBR Opus in 60 ms frames since 2026-11-11 (6 kbps in
  20 ms before), and longer notes go as several messages (below). A client that predates the
  frame fails to decode it as UTF-8 and shows nothing (or "[Encrypted message]") - Android and
  Desktop must read it to show iOS photos.
- iOS: `ContextualMediaFrame` (KaChatCipher.swift); sent by `encryptContextualMessage`,
  read by `KasiaCipher.decrypt` and the push extension's `mediaFrameEnvelope`.

### Photos: quality tiers and multi-part photos

Since 2026-11-11, iOS asks for a quality when an on-chain photo is sent, in 1:1 chats and in
groups (`PhotoQualitySheet`). The Nextcloud route (full quality, uploaded) never asked; iOS has had no
Nextcloud of its own since 5.6, so every iOS photo goes on chain (K Android and K Desktop may still send a Nextcloud link, which iOS previews). Each
tier is a fee budget, and it buys the largest JPEG whose parts' fees add up to no more than
that. Older and other clients may show these photos broken or blank (the owner accepted this).

- **Tiers:** High, up to 1 KAS; Medium, up to 0.5 KAS; Low, up to 0.1 KAS. The sheet shows each
  tier's real fee once the photo has been compressed for it (off the main thread), and "Up to
  …" until then.
- **Byte budgets (`PhotoTier.maxBytes`):** the exact largest total, rounded down about 0.5% for
  header length and extra-input slack:

  | Tier | 1:1 bytes | parts | 1:1 fee | Group bytes | parts | Group fee |
  |---|---|---|---|---|---|---|
  | High | 368,000 (exact 369,799) | 12 | ~0.995 KAS | 243,000 (exact 244,047) | 12 | ~0.996 KAS |
  | Medium | 184,000 (exact 184,904) | 6 | ~0.498 KAS | 121,500 (exact 122,038) | 6 | ~0.498 KAS |
  | Low | 36,000 (exact 36,635) | 2 | ~0.098 KAS | 23,500 (exact 24,013) | 2 | ~0.098 KAS |

- **One part's fee, for a chunk of R bytes** (2 grams of transient mass per transaction byte,
  100 sompi a gram, 272 bytes of input and output, a ~142-byte tagged header):
  - **1:1:** payload = 26 + 4 x ceil((9 + header + R + 61) / 3) in `kchat:1:comm:`. A full
    31,000-byte chunk is a 41,638-byte payload, mass 83,820, 0.0838 KAS.
  - **Groups:** payload = 391 + 2 x (9 + header + R + 16) in the unchanged `gcomm` payload. A
    full 21,000-byte chunk is a 42,719-byte payload, mass 85,982, 0.0860 KAS.
- **Compression (iOS, `ImagePrep.prepareJPEGForTiers`):** the image is re-rendered into a fresh
  bitmap, so orientation is applied and no EXIF, GPS or camera metadata is kept.
  - It picks the largest long edge (3000, 2560, 2240, 2048, 1920, 1600, 1440, 1280, 1080, 960,
    800, 640, 480 or 360 px, never upscaled) at which JPEG quality 0.5 fits the budget.
  - It then takes the highest quality up to 0.85 that still fits at that edge.
  - It goes below 0.5 only at 360 px.
- **Multi-part:** a photo bigger than one part (31,000 bytes in 1:1, 21,000 in groups) is cut
  into raw byte chunks. Each chunk goes as its own message, one transaction each, in index
  order through the send queue, after a balance check for all parts. Each chunk is a binary
  media frame whose header carries `"mediaPart":{"count":N,"id":"<random 16-byte hex>","index":i}`
  (the voice tag, under its own key). The rebuilt media-file JSON carries it between
  `mimeType` and `content`, and part files are named `photo-<i>of<N>.jpg`. The rules are the
  voice tag's: count 2...12, index 1...count, a hex id of 16 to 64 characters, image types
  only, and a malformed tag means a plain photo. A photo of one part is an ordinary untagged
  photo.
- **Reassembly:** join the chunks in index order **only once all N are present**, then decode.
  Until then, show one placeholder bubble ("Receiving… N of M") at the earliest part's place.
- **One message everywhere, as for long voice notes:**
  - Parts belong together by sender (and group id in a group), `id` and `count`.
  - Status is combined, Retry resends only failed parts, and Delete removes all parts.
  - Reply, react and the explorer link use part 1.
  - Unread and the chat list count it once, and only the first part to arrive rings.
  - Save, share and full screen use the joined image.
- **Groups:** photos are now the binary media frame too (`GroupChatService.groupPlaintextData`),
  inside the unchanged `gcomm` payload.
- **Android and Desktop must:**
  - Read the frame in group plaintext.
  - Group `mediaPart` chunks, join them in order once all are there, and decode the JPEG.
  - Show one bubble with "Receiving… N of M" until then.
  - Count, ring, retry and delete the photo once, as above.

### GIFs

Since 2026-11-18 iOS sends animated GIFs on chain, in 1:1 chats and groups. A GIF is an ordinary
photo message with `"mimeType":"image/gif"`: the same binary media frame, the same quality tiers
and byte budgets, and the same `mediaPart` chunks when it is bigger than one transaction (part
files named `animation-<i>of<N>.gif`, a single one `animation.gif`).

- **Where they come from (iOS):** the composer's GIF tile opens Photos showing only animated
  images; a GIF pasted, dropped or picked with Photo goes the same way. No GIF search service is
  used: their terms forbid storing their GIFs, and anything on chain is stored for good.
- **Encoding (iOS, `GIFPrep`):** always re-encoded as a looping GIF with no metadata. Each tier
  takes the largest long edge (480, 400, 360, 320, 280, 240, 200, 160, 128 or 96 px, never
  upscaled) and then every frame, every 2nd or every 3rd (a kept frame shows for the dropped
  ones' time too) that fits its budget. At most the first 300 frames or 30 seconds are read. A
  GIF that fits no tier's budget can't be sent at that tier.
- **Reading:** decode it as an animated GIF and loop it (iOS plays it in the bubble and full
  screen, `AnimatedImageView`). A client that only shows the first frame still shows a picture.
  Previews and the chat list say "GIF".
- **Android and Desktop must:** play `image/gif` messages animated, and join `mediaPart` chunks
  first exactly as for photos.

### Long voice notes (multi-part)

Since 2026-11-11 iOS sends on-chain voice notes at **16 kbps CBR Opus in 60 ms frames**, in
1:1 chats and in groups (group format below). A note is as long as 1 KAS of fees allows:
**2:50 in 1:1, 1:50 in groups**. A note longer than one part is split into parts, and each part
is sent as its own ordinary voice message, one transaction each, in the binary media frame (in
groups, inside the `gcomm` payload: see below). A note of one part's length or less is still
one message with no tag. Nextcloud voice notes are unchanged (iOS sends none since 5.6, and still plays one received).

- **Each part is a complete WebM-Opus file**, playable on its own. Each part's encoder is
  also fed the codec's 312-sample look-ahead from the next part, and the part's Info Duration
  states its real length. A reader that drops each part's pre-skip and cuts it to that
  duration joins the parts with no gap.
- **Part layout at 16 kbps:**
  - libopus 1.5.2 CBR makes each 60 ms packet (12 x 16000 / 8 + 100) / 200 = 120 bytes.
  - A SimpleBlock is 1 ID + 1 size + 4 header + 120 = 126 bytes.
  - Each Cluster of 16 packets costs 10 bytes, and the headers 155.
  - A part of T seconds is N = ceil((T x 48000 + 312) / 2880) packets and
    155 + 126 N + 10 ceil(N / 16) bytes.
- **1:1 limits:**
  - **Part length 14.5 s.** The cap is 31,000 bytes: N <= 243 (244 packets is 31,059 bytes),
    so T <= 14.57 s. A full part is 242 packets, 30,807 bytes.
  - **Note length 170 s (2:50).** A full part is a ~41,386-byte payload (frame, ECIES and
    base64 in `kchat:1:comm:`). Its mass is 2 x (payload + 272 bytes of input and output) =
    83,316, so 0.0833 KAS. 12 full parts (174 s) are 0.9998 KAS and a 13th would pass 1 KAS,
    so the note is 174 s rounded down to 5 s.
- **Fees in 1:1:**

  | Note | Parts | Fee |
  |---|---|---|
  | one full part (14.5 s) | 1 | 0.0833 KAS |
  | 60 s | 5 | 0.346 KAS |
  | 120 s | 9 | 0.691 KAS |
  | 170 s (max) | 12 | 0.977 KAS |
  | 175 s (not allowed) | 13 | 1.007 KAS |
- **Parts per note:** at most 12, a strict bound readers enforce. Both paths' longest notes
  need exactly 12.
- **The tag:** every part carries
  `"voicePart":{"id":"<random 16-byte hex>","index":<1-based>,"count":<N>}`. It goes in the
  frame's header JSON, and in the media-file JSON rebuilt from it, between `mimeType` and
  `content`:
  `{"type":"file","name":"voice-2of12.webm","size":30807,"mimeType":"audio/webm","voicePart":{"id":"…","index":2,"count":12},"content":"data:…"}`.
  Part files are named `voice-<index>of<count>.webm`.
- **Read it defensively:** `count` 2...12, `index` 1...count (integers), `id` hex of 16 to
  64 characters (compare it lowercased), audio types only. A part decodes to at most 25 s. A
  malformed tag means the message is a plain single voice note. Parts belong together when
  they have the same sender, `id` and
  `count`.
- **Sending (iOS):** the balance for all parts is checked before the first goes out. The parts
  then go out in index order, one after another through the send queue, so each one spends the
  previous one's change. Parts never carry a reply envelope, which would take them off the
  frame and past what one transaction holds.
- **Fallback:** a client that doesn't know the tag ignores the unknown key and shows N
  separate, playable voice notes in order. Android, Desktop and older iOS builds do this today.
- **What Android and Desktop must do to show one bubble:**
  - Collapse parts with the same (sender, id, count) into a single audio bubble, at the time
    and position of the earliest part, and hide the other rows.
  - Show the total duration and one scrubber. Play gaplessly: decode each part to PCM in index
    order, drop each part's pre-skip, cut it to its Info Duration, and concatenate.
  - While parts are missing, play what's there in order and say so ("Receiving… 7 of 12").
  - Outgoing: one status for the note (any part failed means Failed, then Sending). Retry
    resends only the failed parts.
  - Reply and react target part 1 (the earliest). Delete removes every part.
  - The chat list, unread counts and notifications count the note once: only the first part
    to arrive bumps unread and rings.
- **iOS notifications:** the push extension lets the first part to arrive ring and count.
  Without the `com.apple.developer.usernotifications.filtering` entitlement (the extension
  doesn't have it) a later part can't be withheld. It is delivered passive instead (no sound,
  no screen wake, no badge) in the same thread, and the quiet notification of the part before
  it is removed. That leaves at most the first banner and one quiet entry per note
  (`voice_part_banners` in the App Group). In the foreground the app lists such a push without
  a banner (`kachat_quiet_voice_part`). Multi-part photos (`mediaPart`) work the same way.
- **Parts arrive as bare txIds:** a part is too big for the push payload, so the extension reads
  it from the Kaspa REST API to find its tag. The push often beats the API to the transaction,
  so the read retries for up to 20 seconds (`fetchTransactionPayload`). The API's `payload` is
  hex of the whole on-chain string: decode it to UTF-8 and strip the `kchat:1:gcomm:` /
  `ciph_msg:1:gcomm:` prefix (`comm` in 1:1) before parsing, as for a push's own payload.
- **Reads that fail:** only a payload-less push that still can't be read joins its sender's
  burst (`part_push_bursts`: by sender in 1:1, by blinded group id in groups, which is already
  per group and sender). One that follows another within 60 seconds is delivered quiet, as a
  later part would be. A part whose tag was read goes by its note's ledger only, so another
  person's note in the same group still rings.
- iOS: `VoicePartTag` / `VoicePartGrouping` (Models.swift), `WebMOpusEncoder.encodeParts`
  (ChatDetailView.swift), `ChatService.sendVoiceNoteParts`, and
  `WebMOpusDecoder.decodePartsToPCMFile` with `LazyMultipartAudioBubble` (MessageBubbleView.swift).

#### In group chats

Since 2026-11-11 every group voice note, short or long, is sealed as the **binary media frame**
above (`0xFF "KCM" 0x01`, header JSON, raw WebM bytes) in place of the base64 media-file JSON.
**Older and other clients (Android, Desktop, older iOS) can't read these until they're
updated:** they show nothing or a blank bubble. The owner accepted this. Group photos use the
same frame (see "Groups" under multi-part photos above). Every other group message stays UTF-8 text.

- **Wire:** the outer `gcomm` payload is unchanged:
  `kchat:1:gcomm:<blinded id>:<epoch>:<sender id>:<sender key>:<msg id>:<ciphertext hex>:<signature>`.
  Only the ChaCha20-Poly1305 plaintext changed: the frame instead of the JSON text. The indexer
  and push server see nothing different.
- **Reading:** decrypt to bytes first. If they start with the magic, rebuild the media-file
  JSON as in 1:1 (with `voicePart` when the header has a valid one). Otherwise decode UTF-8 as
  before, so old text-form group notes keep playing. iOS: `GroupCipher.decryptMessage`, and the
  push extension's `NotificationGroupCipher.decryptMessage`.
- **The tag** is in the frame header JSON, as in 1:1:
  `{"mimeType":"audio\/webm","name":"voice-2of12.webm","size":20024,"voicePart":{"count":12,"id":"…","index":2}}`.
  Parts belong together by (group id, sender, `id`, `count`), with the same parsing rules.
- **Encoding (iOS):** 16 kbps CBR in 60 ms frames, as in 1:1. Parts are at most 9.8 s and
  21,000 bytes of WebM. A note of one part's length or less is one untagged message. The old
  6 kbps / 20 ms layout was left only for the Nextcloud route's on-chain fallback, which iOS no
  longer has since 5.6 (readers still decode it).
- **Cost of a part of R bytes:**
  - Plaintext: 9 bytes of magic and length + ~142 of header + R.
  - Payload: ~391 + 2 x (151 + R + 16) bytes, about 2 payload bytes per audio byte (2.67 with
    the old base64 JSON).
  - Mass: 2 x (payload + 272).
- **Group limits:**
  - **Part length 9.8 s.** The cap is 21,000 bytes: N <= 164 (165 packets is 21,055 bytes),
    so T <= 9.83 s. A full part is 164 packets, 20,929 bytes, a ~42,583-byte payload, mass
    85,710, so 0.0857 KAS.
  - **Note length 110 s (1:50).** 115 s would be 12 parts and 1.007 KAS.
  - The cap is about 42.7 KB of payload and 86,000 of the 100,000 mass ceiling.
- **Fees in groups:**

  | Note | Parts | Fee |
  |---|---|---|
  | one full part (9.8 s) | 1 | 0.0857 KAS |
  | 60 s | 7 | 0.528 KAS |
  | 110 s (max) | 12 | 0.964 KAS |
  | 115 s (not allowed) | 12 | 1.007 KAS |
- **Sending, grouping, playback, Retry, Delete, unread and notifications** work as in 1:1.
  On iOS: `GroupChatService.sendGroupVoiceNoteParts` (the balance for all parts is checked
  first) and `retryGroupVoiceNoteParts`. One bubble per note in `GroupChatDetailView`. Unread
  counts the note once (`unreadCount(for:)`). Only the first part to arrive posts a local
  banner. In the push extension, a later part's push is passive, in the group's thread.
- **Android and Desktop** must read the frame in group plaintext first, then group the parts
  as in 1:1, keyed by (group id, sender, `id`).

### Handshakes

Contains:
- Sender's public key (for key exchange)
- Sender's alias/name
- Encrypted with recipient's public key

### Payments (optional memo)

Same encryption as contextual messages, but attached to a value transfer.

## UTXO Subscription Strategy

```swift
addressesToSubscribe = [
    myAddress,                    // Incoming payments, handshakes
    contact1.selfStashAddress,    // Contact 1's messages
    contact2.selfStashAddress,    // Contact 2's messages
    ...
]
```

When we detect:
- **Our address + we're NOT spending** → Incoming payment/handshake
- **Contact's address + contact IS spending** → Self-stash (message to us)
- **Contact's address + WE are spending** → Outgoing payment to contact

### Subscription Loss and Backstops

The `utxosChanged` subscription is server-side state tied to the gRPC stream: a transparent
reconnect silently drops it while the connection still answers pings. iOS re-sends the
subscription whenever the connection generation changes (see `UtxoSubscriptionManager`) and
runs a catch-up sync for the gap. Independently of that, every platform runs a foreground
indexer poll over contacts as a backstop (desktop 5s, Android 2s, iOS 5s sequential sweep),
plus a 60s fallback poll when the subscription is down and push is off. All paths dedupe by
`txId` on insert.

There is no per-contact "disable realtime" flag or spam detector on any platform.

## Encrypted Backup Envelope

Cloud copies (the Nextcloud `kachat-contacts.json`, the older clients' shared
`kachat-backup.json`, and Android's per-account Google Drive files) are encrypted at rest. These are
the only cloud copies that exist; iOS keeps nothing in iCloud, and since 5.6 iOS has no Nextcloud of its own
(it wrote `kachat-contacts.json` until then; K Android and K Desktop may still use these files). The exported
chat archive (a file the person keeps) uses the same envelope: version 2 on iOS since 5.7, below; version 1 before.

**Envelope** (the file's entire content):

```json
{
  "kachatEncryptedBackup": 1,
  "cipher": "aes-256-gcm",
  "nonce": "<base64, 12 random bytes, fresh per write>",
  "ciphertext": "<base64, AES-256-GCM ciphertext with the 16-byte tag appended>",
  "walletHint": "<first 8 bytes of SHA-256(walletAddress), hex>"
}
```

**Key derivation, version 1** (identical on every platform):
`key = SHA-256( identity_private_key_bytes || UTF8("kachat-backup-v1") )` where
`identity_private_key_bytes` is the raw 32-byte private key of the chatting/identity address
(m/44'/111111'/0'/0/0). Any device holding the seed derives the same key; nothing else can
read the archive.

**Version 2, quantum-safe** (owner, 2027-01-01; what iOS writes since 5.7). The same envelope with `"kachatEncryptedBackup": 2` and another
key. Version 1's comes from the chatting private key, which a quantum computer could work out from the address, and the archive holds
quantum-safe chats and group keys in the clear inside. Version 2's comes from the words:
`key = HKDF-SHA256(ikm: root, salt: UTF8("kachat-archive-v2"), info: "", 32 bytes)`, where `root` is the account's quantum-safe root
(QUANTUM_SAFE_CHATS.md section 4: `HKDF-SHA256(ikm: BIP39 seed, salt: "kachat-pq-v1", info: lowercase chatting address)`).
Test value: `rootA` gives `archiveKeyA` in QUANTUM_SAFE_VECTORS.json. Cipher, nonce, tag and `walletHint` are as above. Readers open
both versions, each with its own key only; a writer that knows version 2 never writes version 1 again, and refuses rather than fall back when
the words can't be read. An app that doesn't know version 2 (iOS before 5.7, K Android and K Desktop until they learn it) says it can't import the file.

**Plaintext** depends on the file: the older clients' `kachat-backup.json` and an exported chat
archive hold the ChatHistoryArchive JSON, schema unchanged, including `desktopState` and any foreign
keys; `kachat-contacts.json` holds the Address Book export JSON (NEXTCLOUD_SYNC.md, "Contacts
only"; iOS wrote it until 5.6 and no longer reads or writes it).

**Phantom rows**: a message whose `txId` is blank or carries a provisional `pending_` id
never reached the chain; exporters MUST NOT emit such rows, and mergers MUST drop them when
encountered in an existing file (they can never be connected to their delivered selves and
otherwise live in the union forever).

**Optional keys (iOS, 2027-01-01)**, which a reader that doesn't know them ignores. On a conversation and on a group: `edits`
(`targetTxId`, `text`, `editTxId`, `blockTime` in ms) and `reactions` (`targetTxId`, `reactorAddress`, `emoji`, `reactionTxId`,
`blockTime`), only ones that went out. On a conversation: `isAccepted`, false while it waits in Message Requests. A reader already at a
group's epoch or past it keeps its own keys, name and members, and still takes the archive's messages and older roots.

**Readers**: if the parsed top level has `kachatEncryptedBackup` 1 or 2, decrypt with that version's key, then parse.
Writers ALWAYS encrypt. iOS refuses anything else: a plaintext `kachat-contacts.json` was never read
or overwritten (iOS reads none at all since 5.6), and a chat archive imported from a file must be an envelope, because nothing in a
plaintext archive is checked against the chain or a key. (Older clients may still read a legacy
plaintext `kachat-backup.json`.) For `kachat-contacts.json` the merge and overwrite rules are
NEXTCLOUD_SYNC.md's "Contacts only", not the archive merge below. Merge-on-upload becomes download, decrypt (if
enveloped), merge, encrypt, upload. `walletHint` lets a device skip a foreign wallet's file
without decrypting; the decrypted archive's own `walletAddress` is still validated as today.
A failed decrypt (wrong seed, corrupt file) aborts before any upload, never overwrites.

## Message Edits

A sender can edit their own earlier **text** message. Nothing on chain changes: the edit is a
new message whose content is this envelope, naming the original by txId:

```json
{"type":"edit","targetTxId":"<txId of the message being edited>","text":"the new text"}
```

It travels exactly like a reaction envelope - inside the normal encrypted contextual content
for 1:1 chats, inside the group-encrypted message for groups, and as the plaintext row content
for public chat rooms (`kchat:1:bcast:<channel>:{"type":"edit",...}`) - and is **never
rendered as a bubble**. Clients intercept it and show the newest edit's text in place of the
original, with a small "edited" mark. Rules, identical on every platform:

- Only the original sender's edits count. The editor is the transaction's sender (1:1: the
  decrypting party; group: the signed sender id; broadcast: the tx signer); an edit naming
  someone else's message is dropped. Clients also refuse edits on their own behalf unless
  the target is theirs.
- Newest by block time wins; an older edit replayed from history never overwrites a newer one.
- Text only. A payment notice, voice message, photo, chess move, reaction or any other
  envelope is never editable; an edit naming one is dropped. A **reply** is editable:
  the edit's `text` replaces the reply's text and the quote is kept
  (`MessageEditCodec.apply`).
- `text` is capped at 4 000 characters. Unknown extra fields are ignored.
- No delete, and no edit window: any time.
- Storage is up to the client (iOS keeps a small edits table beside reactions in each store;
  the original row is never rewritten). The original stays on chain and in explorers.
- **No notification** for an edit - it changes an earlier bubble in place. Clients never
  banner it; push services must not push it (public rooms); the iOS notification extension
  blanks one that arrives anyway (1:1 and groups, where the server cannot see inside).

Reference implementation: `MessageEditCodec` in `Models.swift`; interception in
`ChatService.addMessageToConversation` and `GroupChatService` (next to the reaction branch). Public
chats left the iOS app; clients that still have them intercept edits on every room path too.

## Public Chat Deletes (delete for everyone)

Since 2026-11-25 (owner), a sender can delete their own public chat room message for everyone. The
delete is a room message of its own, sent in the same room:

```json
{"type":"delete","targetTxId":"<txid of the message>"}
```

- **Who may delete:** it counts only from the address that sent the target message, in the same
  room (a room message's sender is its transaction's input address). Anyone else's delete of a
  message does nothing. Never in the machinery rooms (`chess-arena`, `chess-bots`, `kplay-arcade`):
  a move or a result can't be taken back.
- **Clients:**
  - never show a delete as a message;
  - drop the target from their cache;
  - remember the delete (room, txid and the deleter's address), so a later page or block carrying
    the target from that sender doesn't bring it back;
  - announce nothing for it. K's push extension silences one, like edits.
- **The KaChat indexer** removes the target and its reactions and edits from the room's history,
  and sends no push for the delete (indexer repo `docs/ROOM_MESSAGE_DELETES.md`). For a room the
  indexer tracks, the indexer is the truth: K drops any cached message the indexer no longer
  serves within the span a read covers (the newest page up to 90 seconds ago), which covers
  moderator removals and the newest message too.
- **The chain:** the message stays on the Kaspa network. "Delete for everyone" means every K and
  the indexer stop showing it, not that it's erased.
- **K:** Delete for Everyone in a room message's menu, on your own delivered text messages, after
  a confirmation. The message goes once the delete is sent; if it isn't, nothing changes
  (`PublicChatService.deletePublicChatMessage`, `MessageDeleteCodec`). Other clients (Android,
  desktop) need the same parsing to honour deletes; until then they still show the message unless
  their own indexer reads drop it.

## Chat Payments From a Spending Address (`payment_notice`)

Every send screen has a **From**: the chatting address (the default) or one of the person's
spending addresses. A 1:1 chat payment From the **chatting address** is the normal chat payment
(`kchat:1:pay:` payload, memo sealed to the contact's chatting key), found by the payee's
payment detection as always.

A chat payment From a **spending address** is different: the payee has never seen that address,
so they can't tell which chat it belongs to (a `kchat:1:pay:` payload from it would open a
Message Request from a stranger on their side - XP-022). So:

1. **Payer.** The payment is a **plain transfer** (no payload) from the spending address to the
   contact's chatting address. Right after it is accepted, the chatting address sends a
   `payment_notice` in the 1:1 chat (an invisible envelope in the normal encrypted contextual
   content, like a reaction):

   ```json
   {"type":"payment_notice","txId":"a1b2...","amountSompi":123450000,"address":"kaspa:qq...","memo":"rent"}
   ```

   | Field | Type | Required | Meaning |
   |-------|------|----------|---------|
   | `type` | string | yes | Always `"payment_notice"` |
   | `txId` | string | yes | The payment's transaction id (64 lowercase hex) |
   | `amountSompi` | integer | yes | Amount paid, in sompi |
   | `address` | string | yes | The address paid: the **payee's chatting address** |
   | `memo` | string | no | The payer's note, at most 500 characters; omitted when empty. It travels only here |
   | `replaces` | string | no | Since 2026-12-20 (iOS 5.6): the txid of an earlier try of the same payment, when Raise the Fee replaced it (`SubmitTransactionReplacement`). Only one try can land |

   The payer's own bubble ("Sent X KAS - memo") is made by the send flow. If the notice fails
   to send, the payee still has the KAS (shown in their self-chat, below).

2. **Payee.** On a `payment_notice` in a 1:1 chat:
   - If `address` is not this wallet's chatting address, **drop it silently** (no bubble, no
     banner): it is an old app's fresh-address pool payment (see Retired, below).
   - Otherwise **check the chain first** (any contact can send a notice naming any public
     txid - IOS-083). The tx must pay this chatting address exactly `amountSompi`, carry **no
     payload** (a chat payment or a message is never a notice's payment), and none of its inputs
     may be **any address the person owns** or another contact's address. "Owns" means every
     address the app knows as theirs: the chatting address, every revealed spending address,
     every Cold Storage / KasSigner address and every other saved account's addresses (a
     top-up from one of them is public, and a contact must never claim it). A notice that fails
     is dropped.
   - If it passes, render an incoming payment bubble in **that chat**: "Received X KAS", or
     "Received X KAS - <memo>", transaction id = `txId`, timestamp from the notice's block time.
     Deduplicate by `txId`. A message with that txid already stored elsewhere may move into this
     chat **only** if it is an incoming payment from an address that is no contact and none of
     the person's own (a plain transfer shown in the self-chat with "From: <address>") - the
     first notice to claim it wins; check this again after the chain lookup, since another
     notice may have claimed it meanwhile.
     Never move or overwrite anything else: another chat's payment, a message, or anything we
     sent. A later payment fetch finds the txId present and does nothing.
   - No chain answer (not indexed yet, or **any** input whose address isn't resolved - it could be
     one of ours): never move an existing record. With nothing stored yet, show the bubble marked
     unverified (warning) and check again when the notice is read again; a re-check that says the
     claim is false removes that unverified bubble.
   - A bubble a notice filed is confirmed **only** by that notice's chain check. The app's generic
     incoming-payment handling (UTXO resolution, payment sync, warning retries) must never promote
     or move it: remember which txids a notice filed and leave them to the notice.
   - Notification: "Received payment", without the claimed amount.

3. **Payer's other devices.** An outgoing `payment_notice` read back from the indexer makes the
   outgoing payment bubble ("Sent X KAS - memo") in that chat if no message with `txId` exists.

4. **Raise the Fee** (2026-12-20). A replaced try's notice is still on chain, so a notice with `replaces` marks that
   txid as a lost try (per account, newest 500) and removes the bubble its notice filed, if the same sender filed it;
   a later notice naming a lost try is dropped, incoming or read back. If the earlier try lands after all, it stops
   counting as lost. Clients that don't know `replaces` show both tries until the lost one's unverified bubble is
   removed by its chain re-check.

KaPosts tips and payment-request payments (`chat=1`) sent From a spending address follow the
same rule. A plain transfer from an unknown address with no notice stays in the self-chat.

iOS: `ChatService+PaymentPools.swift` (`sendSpendingPaymentNotice`, `handlePaymentNotice`),
`sendPaymentInternal`, `PaymentPoolCodec` (Models.swift), the notification extension's
`isSilentPoolEnvelope`.

## Kaspa Gifts (`kaspa_gift_link`)

Since 2026-12-04 Wallet's Send has **Gift Kaspa**: Kaspa behind a link, shown as a QR code too. The first to open it gets
it, with K or not yet; not opened by the day the giver picked, it's the giver's again. The network holds both rules; no
indexer or server has a part in it. Gifts are by link only (owner, 2026-12-03): none is sent in a chat, though its link can be.

1. **The contract** is `contracts/kaspa_gift.sil` (SilverScript, `silverc` 0.1.0). Its values are two x-only
   keys, the link's one-time one ("recipient" below) and the giver's chatting address's, and `expiresAt`, a UTC time in milliseconds. The redeem script, with the values in place
   (`expiresAt` as six little-endian bytes, so it must be in 2^40 to 2^47):

   ```
   76042426ad45876375768201419d757620 <recipient key> ac6975516776045e85493e876375768201419d7506 <expiresAt>
   76050088526a74a269b07620 <sender key> ac697551676a6868
   ```

   With the recipient `11`x32, the sender `22`x32 and `expiresAt` 1800000000000 it is the script in
   `KaspaGiftSelfTest`. The gift's address is the ordinary P2SH address of that script. The giver pays it with a plain
   transfer, from any address of theirs, that carries no payload.

2. **Spending it** (transaction version 0, sequence 0, sig op count 2 on every input): the signature script is
   `41 <64-byte Schnorr signature> 01`, then `04 <tag>`, then the redeem script pushed (`4c 80 ...`). The network fee
   comes out of the gift.
   - Opening: tag `2426ad45`, signed by the link's one-time key, lock time 0, any time.
   - Taking back: tag `5e85493e`, signed by the giver's chatting key, lock time `expiresAt`, taken once the network's
     median time is past it.
   `scripts/kaspa_gift_check` runs both, and what must fail, through Kaspa's own script engine.

3. **The link.** With `root` as in "Covenants: Waiting Period" (from the seed, so nothing on chain leads to it), `secret` = HKDF-SHA256(`root`, no salt,
   info `gift:<expiresAt in decimal>`, 16 bytes) and the one-time private key = HKDF-SHA256(`secret`, no salt,
   info `kachat-gift-claim-v1`, 32 bytes). The link is `https://share.kdigitalfreedom.app/gift/open#<code>`, `<code>` the URL-safe base64,
   without `=`, of 55 bytes: `01` (mainnet) or `02` (testnet), `secret`, the giver's x-only key, `expiresAt` as six
   little-endian bytes. The QR code holds the same link. Whoever has it opens the gift to their own address, and so can the
   giver, which takes it back early. Lists, quotes and banners never show a gift link's text.

   `expiresAt` is always a quarter of an hour (UTC), rounded up from the time picked, plus a few milliseconds: 0, 1, 2 or 3 on the whole hour, 0 or 1 on the
   other quarters. So the **seed alone finds a gift**: K works out every address one could have (from 2026-12-04 to a year ahead, ten an hour) and asks a
   node which still hold Kaspa, once per account and phone. A gift given for a day at most can end on any whole minute (no milliseconds added, off the
   quarters): K looks at every minute from 30 days back to 2 days ahead. Never drop any of those moments. (Whole hours only until later on 2026-12-04: a client that
   looks at those alone misses gifts ending at 12:15.)

   **The note to oneself** also brings a gift back on another phone, or after the seed is typed in, with those that are over: ordinary encrypted content
   from the chatting address to itself, sent once the Chatting Address can pay for it and never shown:

   ```json
   {"type":"kaspa_gift_link","address":"kaspa:p...","amountSompi":500000000,"expiresAt":1797000000000,"txId":"a1b2..."}
   ```

   Only `expiresAt` is used: the link is made again from it and the seed, and its address must be the one named. A client
   that doesn't know the type should drop it, never show the JSON.

4. **What became of it:** coins on the address, waiting. None, and a transaction that spent it: opened or taken back,
   by the tag in that input's signature script. None and no such transaction: on its way. Two people can open one at the same moment: whose it is, the
   accepted transaction's output says.

5. **Coming back.** The giver's app takes an expired gift back by itself when it's open. It knows its gifts from what it
   saved before paying and from those notes.

## Gift Requests (`kchat:1:giftask:`)

Owner, 2026-12-05. A permanent link for a bio, `https://share.kdigitalfreedom.app/ask/<chatting address without "kaspa:">`
(`kachat://ask/<address>` in the app). Someone new asks its owner for a gift; the owner decides. Built in K for iOS
(owner, 2026-12-05); no indexer has a part in it but the push of `GIFT_REQUEST_PUSH.md`.

**The pot.** `contracts/gift_request_pot.sil` with the owner's x-only chatting key as its one argument; its P2SH address
is worked out from the link's address alone. Two entries (silverc dispatch tags):
- `ask` (`030e3147`), no key: exactly one input and one output; the output pays the pot's own script, is an ordinary
  coin (covenant id zero), holds at least the input minus 250,000 sompi and at least 10,000,000 sompi; the input is at
  least 6,000 DAA old (its `sequence` is 6,000): one request every ten minutes per coin. Signature script: push of the tag, then the redeem script.
- `takeOut` (`8e53bef6`): the owner's Schnorr signature; anything goes. Signature script: the 65-byte signature push,
  the tag, the redeem script.

Anyone adds to the pot with an ordinary send. A link takes requests while some ordinary pot coin holds at least
10,250,000 sompi. The owner's client keeps the pot as up to 5 equal coins (a `takeOut` to the pot itself), so 5 requests
can go back to back and then about one every 2 minutes; fewer coins when the pot is too small to split (a split into k
outputs needs a total of at least (k²−1)·0.12 KAS for its storage mass, and each part at least 0.15 KAS). Each coin
multiplies what spam can burn (at most 250,000 sompi per coin every ten minutes, so about 1.8 KAS a day for 5); the
owner stops spam by taking the pot out, which closes the link. Older clients merge the pot into one coin; either is
valid, and a client remakes the coins only when one is unusable or the count is off by two.

**Version 2, quantum-safe (owner, 2026-12-19).** `contracts/gift_request_pot_v2.sil` is version 1 with MAX_FEE 500,000
sompi (its script pushes `20a107` where version 1 pushes `90d003`; the tags are the same), with the same owner key, so a
link has two pots. Its notes are the same JSON, signed the same way (over version 2's pot address), but the payload is
`kchat:1:giftask:` followed by a quantum-safe box (`FF 4B 51 04`, QUANTUM_SAFE_CHATS.md section 9) to the owner's published
key record, at most 1,900 bytes in all. Someone asking uses version 2 when the owner has a key record, else version 1 (an
owner without one can't open a box). The owner's client turns its link to version 2 once its own key record is readable on
chain, reads both pots' histories, moves version 1's Kaspa to version 2 with `takeOut`, and keeps version 2 as up to 5 coins.
Clients that don't know version 2 keep asking version 1, which is then empty: they say the link isn't taking requests.

**The request.** An `ask` transaction whose payload is `kchat:1:giftask:` followed by the raw bytes of a KasiaCipher
message (nonce, ephemeral key, ciphertext) sealed to the owner's chatting key, sent with the asker's chatting key as
`senderPrivateKey` so their words read it back. The plaintext is JSON: `a` the asker's chatting address (where a gift
goes), `m` a message of at most 100 characters and 300 UTF-8 bytes (the whole payload at most 700 bytes, so a request
always costs less than the cap), `d` a 16-hex mark of the phone for this pot (SHA-256 of a secret kept
in the phone's Keychain and the pot's address, first 8 bytes), so the owner sees the same phone asking again, and `s`
the asker's Schnorr signature (hex) over SHA-256 of `kachat-giftask-v1|<pot address>|<a>|<m>|<d>`, which the owner
checks against `a`'s key: a note `a` didn't sign is dropped. JSON without escaped slashes. A
request costs the pot its network fee (about 0.0011 KAS for a short note).

**Reading.** The owner's client lists the pot address's transactions (the Kaspa REST API), takes those whose input from
the pot has the `ask` tag, opens each payload with its chatting key and drops anything that doesn't open. A gift is an
ordinary payment to `a`.

## Invites

Whoever owns a .kachat username gives someone new about 0.2 KAS to start with, out of a shared pot (INVITES.md has the reasons and the numbers).
No indexer or server has a part in it. Three SilverScript contracts, the same for every account, compiled into `InviteContracts.swift` by
`scripts/invite_check/compile.py`; another client takes the bytes from there, since a pot's address is the hash of its script.

1. **The pot** (`invite_pot.sil`): one P2SH address per network. `invite(count, keeper, nameIdx)` spends one of its coins beside a username: input `nameIdx` is the
   username by `transfer` to its own owner, the next input the pot's coin; the outputs are the same username, `count` x 20,800,000 sompi in the book of `keeper`, and the rest of
   the pot's coin. `count` is 1 to 5, at most one for each 6,048,000 DAA score since the username's coin (lock time = that coin's score + `count` weeks). The username must not be for sale.
   The network fee comes out of the pot, up to 0.03 KAS. It is a version 1 transaction with the username transaction's payload (`kchat:1:name:transfer:<name>`). **A username sent to its own owner is
   this**, not a transfer: a registry's history should call it Invites, and offers made before it still stand. `merge` puts 2 to 8 of the pot's coins of 0.02 to 2 KAS together, by anyone.
2. **The book** (`invite_book.sil`): its script is `head`, the keeper's x-only key, `25`, the pot's script public key with its version (37 bytes), `tail`. `make(link, signature)` puts one behind
   a link: output 0 is 20,400,000 sompi to the link's contract, output 1 the rest to the book (none for the last one). Version 0, one signature operation.
   The keeper's key is HKDF-SHA256(`root`, no salt, info `invite:keeper`, 32 bytes), `root` as in "Covenants: Waiting Period".
3. **The link** (`invite_link.sil`): built as the book is, with the link's key. `open(signature)` sends it anywhere; `goBack()` sends it to the pot once the coin is 25,920,000 DAA score old (30 days;
   155,520,000 for the book), by anyone, with that as the input's sequence.
4. **The link's text** is a gift's, `https://share.kdigitalfreedom.app/gift/open#<code>`: URL-safe base64 without `=` of 49 bytes: `03` (mainnet) or `04` (testnet), `secret` (16), the inviter's
   chatting key (32). The one-time private key is HKDF-SHA256(`secret` + the inviter's key, no salt, info `kachat-invite-claim-v1`, 32 bytes). One's own `secret` is HKDF-SHA256(`root`, no salt,
   info `invite:link:<txid>:<index>` of the book's coin it was made from, 16 bytes): a coin is spent once, so no link is made twice, and the seed finds each one in the book's history. Lists, quotes and
   banners never show its text.
5. **What became of it**: coins on the link's address, waiting. None, and a spend of it: to the pot, returned (or cancelled by whoever made it, who can open it to the pot); anywhere else, opened.

K lets a phone open one, never its own maker, and never an account holding a username: the network can't tell who is new. `InviteSelfTest` and `scripts/invite_check` put every transaction K makes through Kaspa's own rules, and
`contracts/invite_test.rs` everything a thief could try.

## Covenants: Vault

Since 2026-12-14 (K 5.6, testnet first), Wallet > Covenants > Vault, replacing Waiting Period (Coming Soon, never used): Kaspa
that can only leave through a waiting period (10 minutes, 1 hour, 12 hours, 1 day, 3 days or 1 week), during which a separate
**Recovery Phrase** can cancel the withdrawal or sweep the whole vault, only to a **Safe Address**, or send the withdrawal at once to
who it's for (**Speed Up**, 2026-12-16). The account's words can start a withdrawal and **put it back in the vault**, but never finish
one early, and can never cancel or sweep: a leaked phrase or a stolen phone loses the race to the Recovery Phrase. The network holds
all of it; no indexer or server has a part, but for an alert push. It stays quantum resistant after a spend: no address, and no key of
the Recovery Phrase's, is used again once it has been shown. **Everything that holds Kaspa is found from the account's words and any
full node's UTXO set** (2026-12-16): the vaults, what's on hold and the Safe Addresses. History only adds who a withdrawal is for (K
keeps it on the phone) and the list of past ones.

**Trusted Address** (2026-12-15): picked when the vault is made, never one of the account's own addresses, and in every
contract. With the Recovery Phrase lost, the account's words take everything there at once (*escape*), from the vault, its holds
and the Safe Address, and nowhere else: someone with the stolen words can press it too, and only sends the Kaspa to the owner's
own Trusted Address. Vaults of the contracts before 2026-12-16 (testnet only) aren't read any more.

1. **The contracts** are `contracts/vault.sil` (the vault rule), `contracts/vault_hold.sil` (a withdrawal on hold) and
   `contracts/vault_safe.sil` (the Safe Address), `silverc` 0.1.0. `WaitingPeriod.swift` builds both scripts (the type keeps its old name); `scripts/vault_check/compile.py` makes them again.
   - The vault's rules are a **chain of 1,000**, each naming the script of the one after it (`next`), made from the last back. After
     the last, `next` is 35 zero bytes.
   - A vault is its setup `g` (0 to 31), its marker's slot `s` (0 to 31), a random number `n` (0 to 127) and its wait of `w`
     seconds, so no two share a key. The **owner** key of its rule `i`: HKDF-SHA256(`root`, info `vault:<g>:<s>:<n>:<w>:<i>:spend`,
     32 bytes), `root` being HKDF-SHA256(64-byte BIP39 seed, info `kachat-covenants-v1`).
   - The **Recovery Phrase** is its own 12-word BIP39 phrase (no passphrase) giving two keys, whose public halves K keeps and never puts on
     chain: the recovery key `R`, `m/44'/111111'/0'/0/0`, and the Safe Address key `P`, `m/22'/111111'/0'/0/0`.
   - **Every rule has its own of each.** For rule `i` of vault `v` (its key string `<g>:<s>:<n>:<w>`): its recovery key is `R` (x-only) tweaked as
     BIP-341 tweaks a key, by HKDF-SHA256(`R`, info `vault:recovery:<v>:<i>`, 32 bytes), and the scripts hold its BLAKE2b-256
     (`recoveryHash`); its Safe Address key is `P` tweaked by HKDF-SHA256(`P`, info `vault:safe:<v>:<i>`, 32 bytes). Its **Safe Address** is
     P2SH of `vault_safe.sil` with that key, the **escape key** HKDF-SHA256(`root`, info `vault:safe-escape:<v>:<i>`, 32 bytes) and the Trusted
     Address: `spend` (tag `bf4a1660`) is the Safe Address key's signature, anywhere; `escape` (tag `37c3b615`) the escape key's, to the
     Trusted Address only, at most 8 coins, one output. K empties each whole (Move from Safe Address).
   - The **Trusted Address** is a script public key; each contract holds it with its version.
   - The wait is the age of the coin in DAA score, ten a second.
   - **The hold has nobody's name in it** (2026-12-16): its script is the rule's `recoveryHash`, Safe Address, wait, owner key, Trusted
     Address and `next`, so a rule has one hold address whoever a withdrawal is for, and a node shows it. Who it's for is proved by the
     transaction that started it: the payload ends with their script public key (its version first), and a spend shows `head`, that
     transaction as its id hashes it (version 0, signature scripts empty) up to that payload's start. The contract hashes `head`,
     `kvt:2:hold:` and the script of the output it pays with BLAKE2b-256 keyed `TransactionID`, and compares it with the coin's outpoint.

2. **Spending** (transaction version 0, sig op count 1 on every input; arguments first, then `04 <tag>`, then the script pushed):
   - *Start* (vault): the owner's signature, tag `b5db2731`. At most 8 coins. Output 0 is the hold, output 1, if any, `next`. Payload
     `kvt:2:hold:` then who it's for: their script public key, its two version bytes first. *Move* is the same with output 0 `next`, no
     hold and no payload.
   - *Recover* (vault): the rule's recovery x-only key, its signature, tag `0f9275c2`. At most 8 coins, one output: its Safe Address.
   - *Send* (hold): `head`, tag `e445fe19`, no signature, the input's sequence at least the wait. The output at the input's own place pays
     who it's for, so anyone can push several through at once beside coins of their own, and keep what's under the most fee.
   - *Hurry* (hold, Speed Up): `head`, the rule's recovery x-only key, its signature, tag `3d12c82f`: the same with no wait.
   - *Cancel* (hold): the rule's recovery x-only key, its signature, tag `7668511c`, one input, one output: its Safe Address.
   - *Back* (hold, Put Back in Vault): the place of a later rule (a script number, pushed with the fewest bytes), the path to it (320 bytes),
     the rule's owner signature, tag `8a3ae821`, one input, one output: that rule (since 2026-12-21; `f967d589` and `next` only before). The
     hold's last argument is `ahead`, the root of a tree of 1,024 leaves: leaf i is the BLAKE2b-256 of rule i's script public key (its two version
     bytes first) when i comes after the hold's rule, 32 zero bytes otherwise; a node is the BLAKE2b-256 of its left child, then its right. The
     path is the ten siblings from that leaf up. K puts it back on the rule the vault is on now; its input commits two sig ops (the ten hashes
     need more script units than one covers).
   - *Escape* (vault): the secret and the owner's signature, tag `5c364751`. At most 8 coins, one output: the Trusted Address. *Escape* (hold):
     the secret and the signature of the owner key of the rule that started it, tag `5c364751`, one input, one output: the Trusted Address, any
     time until it has left. *Escape* (Safe Address): as above.
   - Start, move, back, send and hurry may pay the network 0.1 KAS at most. What leaves for good may pay more, so a rise in fees can't shut
     the way out: recover and cancel 1 KAS (2026-12-16); the three escapes a hundredth of what they move, 0.1 KAS at least and 1 KAS at most
     (2026-12-31). K pays the node's own rate for these. The vault script holds three signature checks, the hold's four,
     and one runs.

   - *The Trusted Address is hidden* (2026-12-16): each contract holds only BLAKE2b-256 of a 32-byte secret and the Trusted Address's script
     (its version first). The secret is HKDF-SHA256(`root`, info `vault:trusted:<vault seed>:<rule index>`), another for every rule, and
     an escape shows it: `secret`, then the signature.
   - *Versions* (2026-12-16): start, move and back take version 0 only (a later one could tie the outputs to a contract of its own).
     Send and hurry take version 0, or one output: otherwise one output could pay a hold and, say, a name bought from its
     recipient at once. The ways out (recover, cancel, escape) take any version. Every payout has no covenant
     id (`OpOutputCovenantId` is zero): whoever pushes a later version through could otherwise tie it to one, and wallets wouldn't spend it.
   - *The last rule's* `next` is its own Safe Address (2026-12-16), so the words can't walk a vault off its end.

3. **Nothing else is written on chain** (2026-12-15): the public keys and the Trusted Address stay on the phone. A wait is whole
   minutes, 10 minutes to 30 days.

4. **Marker and data coins** (2026-12-15), so the account's words alone find every vault from the UTXO set, which every node
   keeps. `g` is the setup's generation (0, then one more after every reset; restore takes
   every complete one of 32, the newest in use). With nothing on the phone to say which was the last, K starts at a random one
   from 8 to 23, so no stream is used twice.
   - **Key names** (2026-12-16): every info below, and every one of `inherit:`, has `mainnet:` in front of it on mainnet (on testnet-10 `testnet4:` for `vault:`
     since 2026-12-31 and `testnet2:` for `inherit:`, each one's number up with every change of its contracts), so the same words never use one key or stream on both.
   - *Markers*: each vault keeps a coin at slot `s` (0 to 31), a KIP-22 address (P2SH of `20 <x-only> ac`) of
     HKDF-SHA256(`root`, info `vault:mark:<g>:<s>`, 32 bytes), of 20,000,000 sompi plus ((`n` times 65,536 plus the wait in
     minutes) XOR a 24-bit mask, the three bytes of HKDF-SHA256(`root`, info `vault:mark-mask:<g>:<s>`)). (Testnet, 2026-12-15 only: a
     closed vault's coin moved to the
     address of info `vault:closed-mark:<g>:<s>`, 1,000,000 sompi smaller. Read still, never made.)
   - *Data*: 35 coins at KIP-22 addresses of HKDF-SHA256(`root`, info `vault:data:<g>:<j>`, 32 bytes), each 20,000,000 sompi
     plus three bytes (big-endian) of 105: version 3 (1 and 2 were testnet's before), the recovery key (32), the Safe Address key (32), the Trusted Address
     script's length and the script zero-padded to 35, the first four bytes of the SHA-256 of those 101; XORed with
     HKDF-SHA256(`root`, info `vault:data-stream:<g>`, 105 bytes). About 10 KAS per account.
   - Both are paid from an address of the account that isn't its Chatting Address. The data coins go through a temporary KIP-22
     address of HKDF-SHA256(`root`, info `vault:fund:<g>`, 32 bytes), filled by one payment, so the paying address shows one
     ordinary send. What's left there, and every coin of a deleted vault, goes back to the account.
   Restoring reads them, rebuilds each chain and reads every rule's address, hold address and Safe Address: whatever holds Kaspa is there.
   A withdrawal whose start no history can show has no recipient: it can be put back, cancelled or escaped, not sent.

5. **Alerts**: K checks every vault on opening, coming back and on the foreground beat, and warns of a withdrawal this phone didn't
   start, and of Kaspa moved on or swept by anything but this phone. With K closed, the push service sends `vault_spent` when a registered `vault_addresses` entry is spent
   (kachat-indexer docs/VAULT_SPENT_PUSH.md, done); one for something done on this phone is quiet (`VaultSpends`).

`scripts/vault_check` runs K's transactions (`WaitingPeriodSelfTest`, `KACHAT_WAITING_OUT`) and 204 attempts of its own through
Kaspa's own script engine: 228 of 228 as they should be (2026-12-16, after the audit).

## Covenants: Inheritance Vaults

Since 2026-12-16 (K 5.6, testnet first), Wallet > Covenants > Inheritance Vaults: Kaspa that stays put until a date, which its owner moves on by
checking in, and which goes to a Trusted Address if they stop. Its owner finds it from the account's words, the one it's left to from the Trusted
Address, both from any full node's UTXO set alone: no server, no history, nothing handed over.

1. **The contract** is `contracts/inheritance.sil` (`silverc` 0.1.0): `startDay`, `which` (3 bytes), `seal` (24), `limitDays`, the Trusted Address
   (script public keys have their version first) and `unit`, the milliseconds in one of `day`'s steps: 86,400,000. It starts `6b 08 <day, 8 bytes little-endian> 03 <which>`, and only `day` ever changes: whole days
   since 1970 (UTC). Every spend is transaction version 0, sig op count 1 on every input, sequence 0; arguments, then `04 <tag>`, then the script
   pushed. At most 8 coins. A check-in and an end may pay the network 1 KAS at most, a claim (which anyone can push) 0.1. A check-in takes version 0
   only; a claim version 0, or one output, so one output never pays it and another contract at once. What a claim or an end pays has no covenant id.
   - `seal` is the first 24 bytes of `blake2b(owner key | blake2b(backup key) | Reset Address)`, keys X-only. *Shown to a vault*: the owner key,
     `blake2b(backup key)`, the Reset Address.
   - *Check in*: `today`, what's shown, the owner's signature, tag `64102af3`, lock time at least `today` at 00:00 UTC in milliseconds. One output:
     the same contract with `day` = `today + limitDays`, which must be later than before. Coins of different days can go into one.
   - *Claim*: tag `26aa3fc0`, no signature, lock time at least `day` at 00:00 UTC. The output at the input's own place pays the Trusted Address,
     so anyone can push it through beside coins of their own.
   - *End*: what's shown, the owner's signature, tag `1980f71c`, one output: the Reset Address. Any time.
2. **Keys and places**, all HKDF-SHA256 of `root` (Covenants: Vault), 32 bytes, infos starting `inherit:3:`. A setup `g` (0 to 31) is one Reset
   Address for all of its vaults. A vault is its setup, its slot `s` (0 to 31), its own Trusted Address and `which`: the limit in months `m` (7 bits; K makes at most 24 since 2026-12-30,
   1 to 120), the day it was made `d` minus 20,788 (13) and a random number (4), big-endian. Its place is `p = 32g + s`: its owner key is
   `<p>:owner`, its backup key `<p>:backup`, so every vault has a seal of its own. `limitDays` is `m` times 30.436875 rounded up, and one more.
   Testnet has two to try it out with: `m` 126 counts in minutes (`unit` 60,000, every day here a minute, `limitDays` 8), and `m` 127 is one day
   (`limitDays` 2, and K puts Kaspa in to end tomorrow, so a check-in can follow at once).
   - *Addresses kept for the owner*: 12 coins each at KIP-22 addresses of `<name>:<j>`, 20,000,000 sompi plus three bytes (big-endian) each of 36:
     the address (33 bytes: 0 P2PK and its key, 1 P2SH and its hash, 2 or 3 an ECDSA key) and the first three bytes of the SHA-256 of `03` and
     those 33; XORed with `<name>:stream` (36 bytes). `<name>` is `reset:<g>`, or `trusted:<p << 24 | which>`.
   - *Beacon*, for the one it's left to: `contracts/inheritance_beacon.sil`, whose only value is the Trusted Address, so its address follows from
     that alone. Two transactions of four outputs each (0 to 3) leave `seal` there, 45,000,000 sompi plus three bytes (little-endian) a coin.
   - *Marker*: `contracts/inheritance_marker.sil` of `seal` and the byte `20`: 20,000,000 sompi plus `which`.
   - Beacon and marker give their coins back to the backup key only: owner key, backup key, Reset Address, signature, tag `433e8698`. The
     beacon's eight go together, in order.
   - Each vault's coins are paid through a temporary address of its own, KIP-22 of `fund:<p>`, in this order: the setup's Reset Address coins (its
     first vault only), marker, Trusted Address, beacon. Taken back the other way round, so the words can always take back whatever is there.
     Reset Address coins sent again later go through `fund-reset:<g>`, never through a vault's.
   - An account's first setup is the first byte of the SHA-256 of its Reset Address's script, modulo 16; after a reset, the next number. A client
     looks at all 32, so it never has to know which. A vault takes any free slot whose marker address holds no coin. Two phones may still make one
     each in the same slot: read every vault the marker address names.
3. **Finding one**: the owner reads each setup's Reset Address, works out the 32 seals from it, reads their markers, then each one's Trusted
   Address. The one it's left to reads the beacon of each of their own addresses (K: the account's, its Cold Storage's, and any looked up by hand),
   takes every pair of its transactions for a seal, and reads that seal's marker. Anyone can leave coins at either, so a vault is believed only once
   it's found holding Kaspa. Then both try each day from `d + limitDays - 1` to the limit from tomorrow. So whoever knows a Trusted Address can see
   what's left to it, and nothing of its owner's other vaults from the beacon or from what funded it. Two links remain: a check-in, an early end or
   taking the backup back shows the Reset Address, which all of a setup's vaults share; and vaults paid for, or filled, from the same address can be
   followed back to it. The end is 00:00 UTC at the start of `day`: show it as the reader's local date and time. `m` 126 and 127 are never believed
   on mainnet.

`scripts/inheritance_check` runs K's transactions (`InheritanceSelfTest`, `KACHAT_INHERIT_OUT`) and 133 attempts of its own through Kaspa's own script
engine: 152 of 152 as they should be (2026-12-16, after the audit).

## Token Payments in a Chat (`token_payment_notice`)

Since 2026-11-20 a 1:1 chat can send dollars (iOS: the + sheet's **Send Dollars**, which asks
which dollar token, kUSDT today). A token transfer is a KCC-20 covenant transaction built by the
token's own builder: it carries no chat payload, and the payee's coin sits at a P2SH script, not
at their chatting address, so nothing on their side can place it in the chat. So:

1. **Payer.** The transfer sends the token to the contact's **chatting address** (output 0 is the
   recipient's coin). Right after it is accepted, the payer's chatting address sends a
   `token_payment_notice` in the 1:1 chat (an invisible envelope in the normal encrypted
   contextual content, like `payment_notice`):

   ```json
   {"type":"token_payment_notice","token":"kusdt","txId":"a1b2...","index":0,"amount":12500000,"address":"kaspa:qq..."}
   ```

   | Field | Type | Required | Meaning |
   |-------|------|----------|---------|
   | `type` | string | yes | Always `"token_payment_notice"` |
   | `token` | string | yes | The token: `"kusdt"` (kUSDT on the active network's deployment). A client drops a token it doesn't know |
   | `txId` | string | yes | The transfer's transaction id (64 lowercase hex) |
   | `index` | integer | yes | The output holding the payee's new coin |
   | `amount` | integer | yes | Amount in the token's base units (kUSDT: 6 decimals, so 12500000 is 12.50) |
   | `address` | string | yes | The address paid: the **payee's chatting address** |

   No memo. The payer's own bubble ("Sent 12.50 kUSDT") is made by the send flow. A notice
   that can't go (the chatting address has no KAS) is kept and sent once it has some.

2. **Payee.** On a `token_payment_notice` in a 1:1 chat:
   - If `address` is not this wallet's chatting address, or the token is unknown, drop it
     silently.
   - Otherwise **check the chain first** (REST `GET /transactions/{txId}`): output `index` must
     be exactly the coin of `amount` owned by the chatting address's key, i.e. its address is
     the P2SH of the token template with the state `plain(owner: chatting key, amount)` worked
     out locally from the pinned template, and its covenant id must be the token's (the
     explorer's `covenant_id`, else the node's, while the coin is unspent). None of the inputs may
     be any address the person owns or another contact's (same rule as `payment_notice`), and for
     an input that spends a token coin, the owner key in that coin's state (read from the redeem
     script in its `signature_script`: template prefix, then the 112-byte state, owner at bytes
     10-41) may not be the person's own or another contact's either. Without that, a contact could
     claim the person's own Combine Coins, or another contact's send, whose only inputs are coin
     P2SH addresses. A coin spent since still shows in the transaction, so this works when
     history is read again.
   - It passes: an incoming payment bubble in that chat, "Received 12.50 kUSDT", transaction id
     = `txId`. Deduplicate by `txId`; never move or overwrite anything already stored under it.
   - No chain answer (not indexed yet, an unresolved input, or no covenant id from either the
     explorer or the node): show the bubble marked unverified and WITHOUT the claimed amount
     ("Unverified kUSDT payment"), since anyone can make a look-alike coin with plain KAS; a later
     read of the notice checks again, then shows the amount or removes the bubble.
   - Notification: "Received payment", without the amount. The wallet's own "Received kUSDT"
     banner stays quiet for a transfer a notice already filed.

3. **Payer's other devices.** An outgoing `token_payment_notice` read back makes the outgoing
   bubble in that chat if no message with `txId` exists.

The bubble text is "Sent %1$@ %2$@" / "Received %1$@ %2$@" with the amount written with a dot and
no grouping ("12.50") and the token's symbol, so the payment card shows the token's icon and
symbol in place of Kaspa's. Clients older than this show the notice as text until updated.

iOS: `recordTokenPayment`, `handleTokenPaymentNotice`, `checkTokenNoticeOnChain`
(`ChatService+PaymentPools.swift`), `TokenPaymentNoticeContent` (Models.swift), the
notification extension's `isSilentPoolEnvelope`.

### Retired: Fresh-Address Payment Pools (until 5.2)

Up to 5.2 the apps offered contacts fresh spending addresses (`addr_pool`, `addr_pool_request`)
to pay into, with a `payment_notice` naming the pool address. Removed on 2026-10-13 (iOS 6333dd3,
Android 221172a5, Desktop 4c0f1b6). Now:

- Never send `addr_pool` or `addr_pool_request`. Receivers drop both silently (no bubble, no
  banner).
- Offered pools were not revoked. A contact still on 5.2 may pay one of our former pool
  addresses and send a `payment_notice` naming it. Owner decision (XP-023): that notice is
  dropped silently; the KAS is safe on our spending chain (Manage Addresses shows it) but no
  chat shows it. This ends as those contacts update.

## getMempoolEntry Usage

The `getMempoolEntry` RPC is used to speed up message delivery:

| Transaction Type | Need Sender? | Need Payload? | Use getMempoolEntry? |
|-----------------|--------------|---------------|---------------------|
| Self-stash message | No (known from subscription) | Yes | **Yes - primary path** |
| Incoming payment | Yes | Optional | No - REST API needed |
| Incoming handshake | Yes | Yes | No - REST API needed |

For self-stash messages, mempool RPC can reduce message latency from **2-4 seconds** (REST API indexing delay) to **~100ms** (immediate mempool query).

## Implementation Notes

### ChatService UTXO Handler

```swift
// Case 1: UTXO to our address, not us spending
if utxoAddress == myAddress && !weAreSpending {
    // Incoming payment or handshake
    // Need REST API to resolve sender
}

// Case 2: UTXO to contact's address
else if contactAddresses.contains(utxoAddress) {
    if weAreSpending {
        // Outgoing payment we sent
    } else if removedAddresses.contains(utxoAddress) {
        // Contact's self-stash - likely a message
        // Can use getMempoolEntry for fast payload retrieval
    }
}
```

### Message Decryption Filter

When we receive a self-stash notification, the message might not be for us:
- Sender could be messaging another contact
- We decrypt and check the recipient field
- If not for us, discard silently

**Messages this account can't decrypt are stored but never shown.** A message that fails to
decrypt (typically one encrypted for another account that reached this contact's chat through
an account mix-up) is kept with the content `[Encrypted message]`, and a record with exactly
that content is hidden like the cross-device placeholder `📤 Sent via another device`: not in
the chat, not as the chat-list preview, not in search, never counted as unread, no banner. The
record stays, so a later successful decrypt replaces it (real content wins the dedupe) and the
message appears. The match is on the content itself (owner's decision on IOS-108: a contact
typing exactly `[Encrypted message]` is hidden too, an accepted quirk).

## Group keys on a device

A group's keys are stored per account, because two accounts on one device can share a group: deleting
one account, or the group on it, must not touch the other's keys. A listed group with no keys reads as
an empty thread, and normal catch-up can't fix that because its cursors are already past the root. So
the client drops that group's control and message cursors once per launch and walks them again: the
root rewrites the keys, still only from the admin on record, and the messages decrypt. Until then the
group is left out of the push watch list, while a Keychain read error still holds the whole update
back, so a passing failure can't drop a group from the server's list.

## When a send's outcome isn't known

A failed submit isn't always a failed send. If a node may have received the transaction and its answer
never came (a timeout or a dropped stream, not a connection that never opened or a rejection), look its
locally computed id up in the mempool and the REST API: first as for any failed submit, then 6 more
times, 3 seconds apart. If it still isn't found, the outcome is unknown, not failed. The send screen
says "Not confirmed" and "This may have gone through, but the network didn't confirm it. Check your
balance before sending again.", and offers only Done. A chat payment's bubble still reads as failed
until a delivered copy replaces it. A fresh change address is revealed anyway, since the change may be
on it, and a quantum source counts as spent.

A send still pending from before the app last started has nothing left working on it. After an account's
first full sync of a run, its delivered copy replaces it, and anything left is marked failed so Retry
appears. A delivered copy arriving later still replaces it.

## Signed rosters

A `gctl_root`'s `sig` leaves out `members` and `name`, so a member could resend the admin's root with
either one edited. Roots now also carry two optional fields, and `v` stays 1:

- `roster_version`: a number that only goes up. Writers use the time in milliseconds, or the last
  version this device saw plus 1 if that's higher.
- `roster_sig`: hex Schnorr signature by `admin_signing_pub` over these bytes, with every integer an
  8-byte little-endian value:
  `0x01 || "gctl_roster" || group_id (raw) || epoch || roster_version || member count || for each
  member: byte length, bytes || name byte length, name bytes`. Members are the UTF-8 of each lowercased
  address, sorted by those bytes. The name is the UTF-8 of `name` exactly as sent.

Every root an updated client writes carries both, including the self-addressed recovery root.

**Reading**, after `sig` verifies:
1. **Either field present:** verify `roster_sig`, and refuse the root if it's missing or fails. Never
   fall back to rule 2, or editing a signed root would work. The sender doesn't matter.
2. **Neither present:** the sender must be blank or equal the address derived from `admin_signing_pub`
   (version 0, the network's prefix, ignoring case). Blank is allowed because the by-recipient endpoint
   returns no sender until the indexer has resolved one.
3. **Pin:** store the highest `roster_version` applied, per account and group. A root for an older epoch
   only archives that epoch's key, as before. For the same or a newer epoch, a root that's unsigned or
   has a lower version than the pin can't change the name or members: at a newer epoch apply its keys
   and keep the stored name and members, and at the same epoch refuse it. Keys need no such check,
   because only the admin can sign them.
4. **Invites:** a held invite's signed root isn't replaced by an unsigned or lower-version root for the
   same epoch.

**Limits.** The pin only protects a device that has already seen a signed root. A new invitee or a
device restoring from its seed falls back to rule 2 until one arrives. Rule 2 stays weak: a blank sender
passes, and the live block scan reads the sender from the first output, which the transaction's builder
chooses. Those gaps close only once every client signs and unsigned roots can be refused. A device
without a pin can also be shown an older signed roster, since it's still genuinely the admin's. iOS's
push extension doesn't check `roster_sig` for the group name in an invite banner.

**iOS notifications for control messages.** The push extension announces only a readable
`gctl_root` for a group this wallet doesn't hold (an invite). Every other control message (key
rotations on a member change, photo changes, invite answers) and one it can't read is delivered
silently and left for the app, so a group update never makes a sound or raises the badge.

## Group invites

Being sent a `gctl_root` for a group this wallet doesn't hold is only an invite: it waits in Message
Requests until the user answers. A wallet's own groups (the root names it as admin) aren't invites.

A group id isn't tied to its admin: `verifyRootPayload` only proves a root agrees with its own
`admin_signing_pub`, and anyone who knows an id can sign a root for it. So an invite is one admin's
offer of one id, keyed `{group_id}:{admin_signing_pub}` in lowercase hex. Two admins' roots for an id
are two invites, each shown with who sent it, and neither can block the other. Accepting one drops
the others, because a device holds one group per id. A group the device already holds keeps its admin,
and roots for it signed by anyone else are refused. Lowercase a root's `group_id` and
`admin_signing_pub` when it arrives, so an uppercase copy can't pass for a different group.

No server change: everything below travels as ordinary `gctl` and `gcomm` transactions. Each answer
costs a network fee, and one that can't be sent yet is retried at the next catch-up.

**Accept** sends two transactions:
1. A self-addressed `gctl` signed by the wallet's key: `{"type":"gctl_invite_accept","v":2,"group_id","admin_signing_pub","signing_pub","sig"}`,
   where `sig` is Schnorr over `v (1 byte) || "gctl_invite_accept" || group_id (raw bytes) || admin_signing_pub (32 raw bytes)`.
   Honoured only when `signing_pub` is this wallet's own key. A device holding this joins the group
   with no further question, whether the root arrives before or after it, but only from that admin.
   A root from anyone else for the same id is an ordinary invite. v1 (no admin) is ignored.
2. A `gcomm` group message with the plaintext `{"type":"member_status","status":"joined"}`.

**Reject** sends two transactions:
1. A self-addressed `gctl_tombstone` v2, so this admin's offer is never made again:
   `{"type":"gctl_tombstone","v":2,"group_id","signing_pub","admin_signing_pub","sig"}`, where `sig` is
   Schnorr over `v (1 byte) || "gctl_tombstone" || group_id (raw bytes) || admin_signing_pub (32 raw bytes)`.
   Deleting a group publishes the same v2 marker for that group's admin. A v2 marker removes a held
   group only if its admin matches. A v1 marker (no `admin_signing_pub`, signed without it) is still
   honoured and covers that id from any admin, but new ones are only sent when the admin isn't known.
2. The same `gcomm` with `"status":"declined"`, sent with the invite's root and a fresh device id.

A `member_status` message is never a bubble and never notifies. It's sealed and signed like any group
message, so only members can read it, its sender is proven and must be in the roster, and on chain it
looks like any other group message. A client that doesn't handle this type must hide it: unknown
group envelopes otherwise show as raw JSON. Any other message from a member also counts as joined.

### Removed from a group (2026-12-28, iOS 5.6.1)

When the admin removes a member who had joined, the new root goes to everyone else and the removed member gets one more `gctl`, addressed
to them and sealed as any other control message:
`{"type":"gctl_removed","v":1,"group_id","epoch","member","admin_signing_pub","sig"}`. `epoch` is the new one, which they
aren't in, `member` their chatting address, and `sig` is Schnorr by the group's admin signing key over
`v (1 byte) || "gctl_removed" || group_id (raw bytes) || epoch (8 bytes, little-endian) || member (UTF-8, lowercase)`.

It counts only when the signature is good, `member` is this account and `admin_signing_pub` is the held group's admin. The
group then stays in Chats to read, says "You were removed from the group chat" where the composer was, sends nothing, and is
left out of the push registration. It's over as soon as a root for `epoch` or later arrives: they were added back. An invite
from before the removal that was never answered goes too. A client that doesn't know the type ignores it.

## Transaction Payload Formats

Written prefixes use the `kchat:1:` root; the legacy `ciph_msg:1:` root is accepted on read for
every kind below (dual-read, write-new):

```
kchat:1:comm:<alias>:<base64_encrypted>       # Contextual message
kchat:1:dm:<inboxTag>:<alias>:<base64_encrypted>  # First-contact message: comm + the recipient's inbox tag (NO_HANDSHAKE_MESSAGING.md)
kchat:1:pay:<base64_encrypted>                # Payment with memo
kchat:1:handshake:<encrypted_hex>             # Handshake
kchat:1:self_stash:<data>                     # Self-stash metadata
kchat:1:bcast:<channel>:<content>             # Broadcast channel post (plaintext)
kchat:1:gcomm:...                             # Group chat message (see GroupCipher)
kchat:1:gctl:...                              # Group chat control message
```

## Fees

- **Message (self-stash)**: ~0.0001-0.001 KAS (depends on payload size)
- **Payment**: Standard Kaspa fee + tiny payload if memo
- **Handshake**: ~0.2 KAS transfer + standard fee

## Summary

| Operation | TX Direction | Payload | Sender from UTXO? | Fast Path? |
|-----------|-------------|---------|-------------------|------------|
| Send message | Self → Self | Encrypted message | Yes (subscription) | getMempoolEntry |
| Send payment | Self → Recipient | Optional memo | N/A (we're sender) | Immediate |
| Receive payment | Sender → Self | Optional memo | No | REST API |
| Send handshake | Self → Recipient | Key exchange | N/A (we're sender) | Immediate |
| Receive handshake | Sender → Self | Key exchange | No | REST API |

## Call messages (ignored since 2026-11-11)

KaChat for iPhone has no voice or video calls: no CallKit, PushKit, WebRTC or Nextcloud Talk, and
it never sends a call message. Other clients (and older iPhone builds) may still send the call
envelopes as ordinary encrypted 1:1 messages: JSON objects whose `type` starts with `call_`
(`call_invite`, `call_request`, `call_response`, `call_end`). The iPhone app recognizes them by
that `type` alone (`CallSignal.isCallSignal` in Models.swift) and drops them on arrival
(`addMessageToConversation`): no bubble, no unread count, no notification, never raw JSON. One an
older build already stored is hidden like the other placeholders (`ChatMessage.isHiddenPlaceholder`).
The notification extension silences their pushes the same way (`isCallSignal` in
NotificationService.swift). Nothing ever answers them, so a caller on another client rings out.


## @mentions by username (2026-11-24)

Only someone with a .kachat username can be mentioned. A token is `@name` or `@name.kachat`
(any case; `a-z 0-9 -`, 1-32 characters, no hyphen at either end), after the start of the text, a
space or an opening bracket or quote, ending at the next character outside `a-z 0-9 -`.

- **Group chats:** the wire format is unchanged: the sender's client replaces each `@name` of a
  member with `@<member address>` before sealing, and readers show it as their name for that
  member. A mention of me is `@<my address>` in the text (what "Only Notify if I'm Mentioned"
  checks).
- **Public chats (rooms):** plain text, `@name` as typed. A message mentions me when one of its
  tokens is my username. Clients style and link the token (iPhone opens the profile).
- **KaPost:** plain `@name` in the post text, plus the mentioned keys in the signed `mentions`
  array (KAPOSTS_INDEXER.md), which is what notifies them.
