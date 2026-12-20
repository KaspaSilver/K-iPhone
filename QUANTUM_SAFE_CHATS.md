# Quantum-safe chats (design, not built)

Status: **being built on the `pq-k` branch** (2026-12-18; build plan in QUANTUM_SAFE_CHATS_BUILD.md). iOS is the reference; Android, Desktop and the
extension must follow the wire formats exactly, and must ship the **read** side before iOS sends
anything new (section 12).

Research update (2026-12-08): the cryptography was tried on every platform K ships on, iOS 16
included, and the libraries agree byte for byte (section 13). The plan now works on every device K
supports, with no "needs iOS 26" case, and puts an ML-DSA signing key in the first key record
(section 5.1). Risks are in section 17.

## 1. The problem: harvest now, decrypt later

Every KaChat message lives on the Kaspa chain forever. Anyone can copy it today and keep it until a
large quantum computer exists, then break the key exchange and read it.

Today a 1:1 message is ECIES (`KaChatCipher.swift`): a one-time secp256k1 key, ECDH with the
recipient's key (taken from their address), HKDF-SHA256, ChaCha20-Poly1305. The sealed blob is
`nonce (12) || ephemeral public key (33, compressed) || ciphertext || tag (16)`. Both public keys are
public, so Shor's algorithm gives the shared secret and the message.

What is exposed today, by kind:

| Data on chain | How it's sealed today | Exposed to a future quantum attacker |
|---|---|---|
| `comm` / `dm` messages, photos, voice notes | ECIES to the recipient | Yes |
| `pay` memos, `payment_notice` | ECIES to the recipient | Yes |
| Read-back of your own sends | ECIES, one-time key derived from the chatting private key | Yes (the chatting private key itself falls to Shor) |
| `self_stash` notes (`saved_handshake`, contact notes) | ECIES to your own key | Yes |
| Group roots to members (`gctl_root`, `gctl_epoch`) | ECIES to each member | Yes, and with it every message of that epoch |
| Admin's group recovery copy (carries `groupSeed`) | ECIES to your own key | Yes, and with it **every epoch** of that group (epoch roots are derived from the seed) |
| Group messages (`gcomm`) | Symmetric (ChaCha20-Poly1305) | Only through the root keys above |
| Handshakes (older clients, Kasia) | ECIES | Yes |

Not in scope: metadata (who wrote to whom, when, amounts) is public now and stays public;
signatures (Schnorr) can be forged by a quantum computer later, but forgery doesn't reveal old
messages (section 14 covers the follow-up). Funds are a separate problem, already handled by
quantum-safe (KIP-22) addresses. **Messages already on chain can't be protected**: only what is
sent after this ships.

**What Kaspa itself is doing doesn't cover this** (checked 2026-12-08). Kaspa core's quantum work is
about money and consensus: a hash-based replacement for MuHash in the UTXO commitment (a hard fork),
and Lamport / one-time-signature spending through covenants (Toccata, no fork; Shorless's
kaspa-ots-chain is one). Those protect coins and signatures. None of it encrypts anything, so the
harvest problem for messages stays K's to solve, at the message layer, as below. It also means K
doesn't need new chatting addresses for this: once every secret comes from the seed (section 4), a
chatting key broken by Shor no longer opens upgraded messages.

## 2. Goals

- New 1:1 chats, payment memos and groups can't be read even by a future quantum computer.
- The user does nothing: an upgrade happens by itself on the next message once both apps support it.
- Normal fees after a one-time setup per conversation. Upgraded messages are slightly **smaller** than
  today's.
- Seed restore keeps working: a new device with the seed reads everything, including its own sends.
- No indexer change for messages: the payload kinds (`comm`, `dm`, `pay`, `gctl`, `gcomm`) and aliases
  stay as they are. Only the sealed bytes change.
- Never weaker than today: the new key mixes in today's secp256k1 ECDH, so breaking only the
  post-quantum part gains nothing.

## 3. Overview

1. **Each account publishes one post-quantum public key** on chain (section 5), once.
2. **Self-addressed data switches to a symmetric key from the seed** (section 4). No other party is
   involved, no size cost, so this ships first.
3. **A conversation upgrades once** (section 6): the next message to someone with a published key
   carries a one-time **setup** (an X-Wing encapsulation, ~1.1 KB). Both sides derive a **conversation
   key** from it.
4. **Every later message** in both directions is sealed with symmetric keys from the conversation key
   (section 7). No per-message post-quantum data, so the fee is back to normal.
5. **Groups** carry their keys over the upgraded 1:1 channels and stop deriving epoch keys from a
   seed that was ever sent the old way (section 9).

The KEM is **X-Wing** (ML-KEM-768 combined with X25519, `draft-connolly-cfrg-xwing-kem`). Sizes:
public key 1216 bytes, ciphertext 1120 bytes, shared secret 32 bytes, private key seed 32 bytes. The
signing key is **ML-DSA-65** (FIPS 204): public key 1952 bytes, signature 3309 bytes. Each platform's
library is in section 13.

## 4. Keys from the seed

All new secrets come from the **BIP39 seed bytes** (64 bytes, passphrase included), never from the
chatting private key. A quantum computer can recover the chatting private key from its public key,
but not the seed, so nothing derived from the seed falls with it.

```
root       = HKDF-SHA256(ikm = seed64, salt = "kachat-pq-v1",     info = UTF8(chatting address, lowercase), 32 bytes)
K_self     = HKDF-SHA256(ikm = root,   salt = "kachat-self-v1",   info = "",        32 bytes)
pqSeed(k)  = HKDF-SHA256(ikm = root,   salt = "kachat-pq-kem-v1", info = u32le(k),  32 bytes)
sigSeed(k) = HKDF-SHA256(ikm = root,   salt = "kachat-pq-sig-v1", info = u32le(k),  32 bytes)
pqKey(k)   = X-Wing key from the 32-byte seed pqSeed(k)
sigKey(k)  = ML-DSA-65 key from the 32-byte seed sigSeed(k) (FIPS 204 KeyGen_internal, xi = sigSeed(k))
```

Both keys come from a 32-byte seed, and every library tested (section 13.4) makes the same public key
from the same seed. That's what lets a restored seed, or another client, rebuild them.

The chatting address (built, 2026-12-18) replaced "hrp, chatting index, wallet family" here: K iPhone
keeps the index and family in settings a reinstall clears, while the address is the account itself.
It still keeps two accounts on one seed, and mainnet and testnet, apart. Every value here is in
`QUANTUM_SAFE_VECTORS.json`.

- `k` is the key id (`kid`), starting at 0. A new `kid` only on a deliberate key change (section 5.3).
- Every KaChat account today is created or imported from a seed. If a client ever adds key-only
  import, that account can't use quantum-safe chats (it shows "Needs a seed phrase").

### 4.1 Self-sealed data (`K_self`)

Everything a client seals only to itself moves to symmetric encryption with `K_self`:

- `self_stash` notes (`saved_handshake`, contact notes, and the new `pq_key`'s companions),
- the admin's group recovery copy (it carries `groupSeed`),
- the conversation-key wrap in a setup (section 6.2).

Format: magic and type `0xFF 0x4B 0x51 0x03` ("\xFFKQ", self-sealed), then
`nonce (12) || ChaCha20-Poly1305(K_self, nonce, plaintext, aad = magic||type) || tag (16)`. It's 33
bytes shorter than ECIES to yourself, so slightly cheaper. Old notes stay on chain as they are; only new
ones are protected.

Optional, low priority: the Nextcloud backup envelope's key comes from the chatting private key
(`MESSAGING.md`, "Encrypted Backup Envelope"). The file isn't public, but a v2 envelope could use
`HKDF(seed64, salt = "kachat-backup-v2", info = acct)`.

## 5. Publishing the post-quantum key

### 5.1 Record

A self-stash transaction from the chatting address back to itself:

```
kchat:1:self_stash:pq_key:<record bytes>   (raw, as every self-stash note's bytes are; built 2026-12-18)
```

`record` (binary, 6558 bytes for kid 0):

```
"KPQK" (4) || v = 1 (1) || kid u32le (4) || created_ms u64le (8)
  || pk (1216, X-Wing) || spk (1952, ML-DSA-65)
  || sig (64) || qsig (3309) [ || prev_qsig (3309), only when kid > 0 ]

m         = "kachat-pq-key-v1" || v || kid || created_ms || pk || spk || UTF8(chatting address, lowercase)
sig       = Schnorr(chatting key) over SHA-256(m)
qsig      = ML-DSA-65.Sign(sigKey(kid),   m, context = "kachat-pq-key-v1")
prev_qsig = ML-DSA-65.Sign(sigKey(kid-1), m, context = "kachat-pq-key-change-v1")
```

The record isn't encrypted: it's public keys. The address comes from the transaction's sender and is
signed into `m`, so a record can't be replayed under another address.

- `sig` ties the record to the chatting address today. `qsig` proves the holder of `spk` made it.
  Readers require both.
- `prev_qsig` (key changes only) is signed by the **previous** ML-DSA key, which comes from the seed, so
  the real owner can always make it. After quantum computers exist Schnorr can be forged, but this
  can't: a key change without a valid `prev_qsig` is refused (5.3).
- ML-DSA signing may be randomized (hedged); only verification has to agree across clients.
- Size: the payload is about 6.6 KB (raw, not base64), about 0.013 KAS once per account (section 10). It goes
  through the self-stash send path, not the composer, so `MessageFeeLimit`'s "Use a High Fee?" (above
  0.01 KAS) must not apply to it. A key change adds `prev_qsig`, about 4.4 KB more.
- Why in v1 and not later: a record published without `spk` can never get one that readers trust once
  Schnorr is breakable. Each account publishes once, so the first record has to be the complete one.

### 5.2 Finding someone's key

- Ask the indexer `GET /self-stash/by-owner?owner=<address>&scope=pq_key` (the same endpoint the
  saved-handshake notes use). **Indexer handoff:** confirm it stores and serves any `self_stash`
  scope; if it filters by scope, add `pq_key` (handoff doc in the indexer repo, no indexer code from
  here).
- Fallback when the indexer can't answer: scan the address's transactions on the REST API for the
  prefix (slow; only on demand).
- Verify `sig`, `qsig` (and `prev_qsig` for kid > 0), and that the transaction's sender is the
  address. Ignore anything that fails.
- Cache per address: "has key (kid, pk)", "no key, checked at T" (re-check after 24 h or when they
  message us), "invalid".

### 5.3 Pinning and key changes

- **Pin the earliest valid record** per address and kid (lowest DAA score / block time). A later record
  with the **same** kid and a different key is ignored.
- A record with a **higher** kid is a key change, accepted only when its `prev_qsig` verifies under the
  pinned record's `spk` (kid − 1; a jump of more than one kid needs every record in between). Then
  start a new setup on the next send, and show a system line in the chat ("aurora.kachat's
  quantum-safe key changed"). A forged change fails `prev_qsig` even after Schnorr falls, so it's
  ignored, not shown.
- What's still open after quantum computers exist: an account that **never** published a record could
  have a first one forged for it. Publishing early (5.4) closes that for everyone who updates in time.
- Clients never publish a higher kid on their own. Only "Reset quantum-safe key" in settings does
  (an advanced action, for a device the user believes was compromised).

### 5.4 When the key gets published

- Once per account, after the chatting address first has enough KAS. Silent, retried at the next
  launch if it fails. Never blocks sending.
- New accounts: automatic (mentioned on the onboarding "How KaChat Uses Kaspa" page).
- Existing accounts: one "Quantum-safe chats" sheet after updating (section 11.1). **Decision needed**,
  section 15.
- A wallet that already sees its own `pq_key` on chain (restored seed, second device) never publishes
  again.

## 6. Upgrading a conversation

### 6.1 When

The sender (A) upgrades the conversation with B on its next `comm`, `dm`, `pay` memo or
`payment_notice` to B when all of these hold:

1. quantum-safe chats are on for A's account (section 11.3),
2. A's app can encapsulate (every supported device, iOS 16 included, section 13),
3. B has a valid pinned `pq_key`,
4. no conversation key exists yet for A and B (from either side), or B's key changed.

B doesn't need A's key. The initiator encapsulates to the responder only, and both use the result.
Neither side ever sends a separate upgrade transaction: the setup rides on a real message.

If A can't afford the extra ~1.5 KB right now but can afford the plain message, send the plain message
and try again on the next send. Messaging is never blocked by the upgrade.

### 6.2 Setup message

```
(ss_x, ct) = X-Wing.Encapsulate(pk_B)           // CryptoKit: pk_B.encapsulate()
ss_ec      = ECDH_secp256k1(A chatting private key, B chatting public key)   // as KaChatCipher does today
conv_id    = first 8 bytes of SHA-256("kachat-pq-conv-id-v1" || ct)
CK         = HKDF-SHA256(ikm = ss_x || ss_ec, salt = conv_id,
                         info = "kachat-pq-ck-v1" || UTF8(A lowercase) || UTF8(B lowercase), 32 bytes)
```

Sealed blob (replaces today's ECIES blob after the alias, base64 as today):

```
0xFF 0x4B 0x51 0x01                       magic "\xFFKQ" + type 1 = setup
kid_B u32le (4)                           which of B's keys
ct (1120)                                 X-Wing ciphertext
wrap_nonce (12) || wrap (32 + 16)         CK sealed with A's K_self, aad = "kachat-pq-wrap-v1" || conv_id || UTF8(B)
nonce (12) || body || tag (16)            the actual message, sealed as in section 7
```

- **B** decapsulates `ct` with `pqKey(kid_B)`, computes `ss_ec` the same way from its side, and gets
  `CK`. Any of B's devices with the seed can do this, at any time, from the chain alone.
- **A's other devices** (and A after a seed restore) open `wrap` with `K_self`. ML-KEM encapsulation is
  random, so this wrap is the only way the initiator gets `CK` back.

### 6.3 No first-reply copy (dropped, 2026-12-18)

An earlier draft had the responder's first reply carry a `K_self` copy of `CK` (type 4), so only one
of B's devices would need X-Wing. Every device K supports can decapsulate (section 13), the push
extension included if it ever needs to, so B's devices each get `CK` from A's setup on chain, and
type 4 doesn't exist. Types are 1 (setup), 2 (message) and 3 (self-sealed).

### 6.4 Both start at once

If A and B each send a setup before seeing the other's, two conversation keys exist. Both stay valid
and every message names its `conv_id`, so both decrypt. For sending, every device uses the setup
**accepted first on chain** (lower DAA score; tie: lower `conv_id`) and switches to it as soon as it
sees both.

## 7. Messages after the upgrade

```
K_dir(S) = HKDF-SHA256(ikm = CK, salt = conv_id, info = "kachat-pq-dir-v1" || UTF8(S lowercase), 32 bytes)
```

`S` is the sending address, so the two directions never share a key.

```
0xFF 0x4B 0x51 0x02 || conv_id (8) || nonce (12, random) || ChaCha20-Poly1305(K_dir(S), nonce, plaintext,
                                                              aad = magic||type||conv_id) || tag (16)
```

- Plaintext is exactly what is sealed today: UTF-8 text, the binary media frame (`0xFF "KCM"`),
  payment memos, call setup, group control JSON.
- Overhead is 40 bytes against today's 61, so every upgraded message is **21 bytes smaller**.
- Stateless: no ratchet, no counters to sync. Messages can arrive out of order, from several devices,
  or years later after a seed restore. Random 96-bit nonces under one direction key are safe far past
  any chat's lifetime.
- Read-back of your own sends works on every device that holds `CK`.
- **No downgrade:** once a conversation has a `CK`, a client never sends that peer a plain ECIES
  message again. If one arrives from the peer anyway (an old device of theirs), it's shown normally,
  and its info says "Standard encryption".

### 7.1 Telling formats apart

Today's blobs start with a random nonce, so any first bytes can occur. Readers:

1. If the blob starts with `0xFF 0x4B 0x51` and the type is known, try that format.
2. If that fails authentication, or the magic isn't there, decrypt it the way it's done today.
3. If both fail: an unknown type shows **"Update KaChat to read this message"**; anything else stays
   "[Encrypted message]" as now.

A plain message can start with the magic by chance (1 in 16.7 million); step 2 still reads it, so it
costs only one extra failed check.

### 7.2 Missing keys

A type-2 message whose `conv_id` isn't known yet (the setup hasn't been fetched) waits as
"Waiting for keys…", is retried after the next history fetch, and never becomes a lasting failure on
its own. A full history fetch processes setups (type 1) before type-2 messages.

## 8. Requests and payments

- **First contact (`dm`)**: a `dm` to someone with a published key carries the setup. The inbox tag and
  Message Requests work exactly as in `NO_HANDSHAKE_MESSAGING.md`. A request shows the same content once
  accepted.
- **Payments**: the memo of `kchat:1:pay:` and `payment_notice` use type 2 (or type 1 if this payment is
  what upgrades the chat). The transfer itself is unchanged.
- **Kasia and older clients** never publish a key, so chats with them stay as they are today.

## 9. Groups

Epoch roots used to be `HKDF(groupSeed, ...)`, and every copy of a root (and the admin's recovery copy, which carries
`groupSeed`) went to its member sealed the old way. One harvested recovery copy gives every epoch of that group, past and
future. So a quantum-safe epoch has a fresh random root, and every copy of it goes out sealed the new way. As built on
iOS (2026-12-19):

### 9.1 The box (type 4)

```
FF4B5104 || kid u32le || ct (1120) || nonce (12) || body || tag (16)
key = HKDF-SHA256(ikm = ssX, salt = "kachat-pq-box-v1", info = UTF8(recipient chatting address, lowercase))
aad = the first 1128 bytes (magic, type, kid, ct)
```

One message to one person's published key (`kid`), with no chat around it: X-Wing's encapsulation alone (it already holds
X25519 and ML-KEM together), so only the recipient's words open it, on any of their devices, with no sender needed (the
indexer's by-recipient answer may not have one). `QUANTUM_SAFE_VECTORS.json` has one (`boxBlob`).

### 9.2 Control messages

A group is quantum-safe while its **current epoch's** keys went out this way. Each phone keeps, per account, which epochs
of which group did: the admin's as it makes them, everyone's from how each root opened (a box, or the admin's own copy,
type 3), so a restored phone knows again from the chain. In such an epoch every `gctl` the admin sends about the group
(roots, renames, the photo) is:
- to a member: a box to their pinned key, in the same `kchat:1:gctl:{recipient_xonly}:{hex}` wire shape;
- to the admin's own address (its other devices, a restore): self-sealed (type 3), `groupSeed` still inside.

No `gctl_epoch` notice goes out: K never reads one, and nothing that can't open the root needs it. Group messages
(`gcomm`) are unchanged. `blindingKey` still comes from `groupSeed`: for a group whose seed went out the old way, that
only lets someone link its messages together (metadata), not read them.

### 9.3 When a group is quantum-safe (owner, 2026-12-19: "Should be automatic. Refuse.")

- **New group:** quantum-safe from the start when every member it's made with has a published key; otherwise the old
  way until they do.
- **Existing group:** the admin's K turns it quantum-safe by itself, on its catch-up, once every member has a key: a new
  epoch with no member change, about 0.005 KAS a member. One that fails is tried again 6 hours later.
- **Any membership change** checks first: a new epoch is quantum-safe when everyone in it has a key.
- **Adding someone with no key to a quantum-safe group is refused**, with their name ("can't join this quantum-safe
  group until they update K"); one who couldn't be checked is refused with "try again". Never let in the old way.
- Clients that can't open a box can't read the group from then on (as for 1:1 chats).
- The push extension can't open a box (it never has the words): one from someone who isn't the admin of a group held
  on the phone, nor this account, can only be an invite, and rings "You were invited to a group chat" by the usual
  invite rules (blocked admins, once a day each); anything else stays quiet for the app.

## 10. Costs

At the minimum fee KaChat uses (`KaspaFeePolicy`: 100 sompi per gram, 2 grams per payload byte, so
**about 200 sompi per byte**, more on a busy network). A short message today costs about 0.002 KAS
(the onboarding's "5 Kaspa is enough for about 2500 messages").

| What | When | Extra cost |
|---|---|---|
| Publishing your keys (`pq_key` with X-Wing and ML-DSA, ~8.8 KB payload) | Once per account | about 0.018 KAS |
| A key change (adds `prev_qsig`, ~13.2 KB payload) | Only on Reset Quantum-Safe Key | about 0.026 KAS |
| Setup on the first message to someone (+~1.54 KB) | Once per conversation | about 0.003 KAS |
| Responder's wrap (+~80 bytes) | Once per conversation, on their first reply | about 0.00016 KAS |
| Every later message (21 bytes smaller) | Each message | about 0.00006 KAS **cheaper** |
| Self-stash notes (33 bytes smaller) | Each note | slightly cheaper |
| Group upgrade | Once per group | a normal root message per member, plus a setup for any member without a conversation key |

A conversation pays back its setup after about 50 messages. Measure the real numbers on testnet before
release; the transaction around the payload adds the same base cost it does today.

## 11. UI

The rule: users shouldn't have to understand any of this. Nothing asks for a choice in normal use,
nothing looks broken when a chat isn't upgraded yet, and the words are plain ("quantum-safe", never
"ML-KEM" or "post-quantum" in the UI). KaChat already calls KIP-22 addresses "Quantum-safe", so chats
use the same word and the same shield icon.

### 11.1 After updating (existing accounts, once)

A sheet on the first launch after the update, after any What's New content:

```
┌───────────────────────────────────────┐
│               (shield)                │
│         Quantum-Safe Chats            │
│                                       │
│ Your messages are stored on the Kaspa │
│ network forever. Future computers may │
│ break today's encryption, so KaChat   │
│ now protects new messages against     │
│ that.                                 │
│                                       │
│ • It's automatic. Each chat upgrades  │
│   once both of you have updated.      │
│ • One-time network fee of about       │
│   0.02 KAS for your account.          │
│ • Earlier messages can't be upgraded. │
│                                       │
│ [          Turn On          ]         │
│              Not Now                  │
└───────────────────────────────────────┘
```

- **Turn On** publishes the key in the background and dismisses at once. No Face ID (it's a self-send
  like a message, and messages don't ask).
- With no KAS: the button reads **Turn On When Funded**, and the key goes out after the first deposit.
- **Not Now** leaves it off. Settings has the switch (11.3), and the sheet never comes back.
- New accounts skip the sheet: on by default, explained by one added line on the onboarding page "How
  KaChat Uses Kaspa".

### 11.2 Inside a chat

- **Header:** an upgraded chat shows a small shield beside the name in the header pill. Tapping the
  name opens the contact info as today. A chat that isn't upgraded shows nothing extra, so nothing looks
  broken.
- **System line** at the point of upgrade, on both sides, centred like the "Today" divider:
  `(shield) Messages from here on are quantum-safe`. Tapping it opens the explainer (11.7).
- **Key change:** `(shield) aurora.kachat's quantum-safe key changed`, tappable for what it means.
- **Message details:** the held message's menu (`messageActions`) gets an "Encryption"
  line, either "Quantum-safe" or "Standard". No badge on every bubble.
- **"Update KaChat to read this message"** bubble for unknown types (an old app on another device),
  with an **Update** button to the App Store.
- **"Waiting for keys…"** for a type-2 message whose setup isn't fetched yet (7.2). It resolves by itself.

### 11.3 Settings > Security > Quantum-Safe Chats

```
Quantum-Safe Chats                    On  >
```

Detail screen:

```
[x] Upgrade my chats automatically

Your key        Published Nov 6, 2026
                (or: Publishing… / Waiting for KAS / Not published)
Chats           12 of 18 quantum-safe

Chats upgrade by themselves once both people have
updated KaChat. Messages sent before can't be
upgraded.  Learn More

Advanced
  Reset Quantum-Safe Key         (red, confirmation)
```

- The switch only controls whether this account **starts** upgrades. A key already on chain can't be
  removed, so people can still start quantum-safe chats with you, and you still read them. The footer
  says so when the switch is off and a key exists.
- **Reset Quantum-Safe Key** publishes a new `kid` after a confirmation: "Only do this if you think
  someone has your seed phrase. Your contacts will see that your key changed." This is the one place
  that asks for Face ID, the same as delete.

### 11.4 Contact info (`ChatInfoView`)

An "Encryption" row under the address:

- **Quantum-safe** (shield), "since Nov 6, 2026",
- **Standard** with the footnote "aurora.kachat's app hasn't turned on quantum-safe chats yet. This
  chat upgrades by itself when it does." No nagging, no prompt to message them about it.

### 11.5 Sending money

- The Review screen is unchanged unless this payment is the one that upgrades the chat. Then one quiet
  line under the network fee reads "Includes a one-time quantum-safe setup", and the fee shown already
  includes it.
- Messages have no review screen, so their small one-time extra isn't shown.

### 11.6 Groups

As built (owner, 2026-12-19: automatic, and refuse; no button, no "Add Anyway"):
- Group Info's **Encryption** row: Quantum-Safe or Standard, the latter with "Becomes quantum-safe by itself once every
  member has updated K." A tap opens the explainer.
- The line "Messages from here on are quantum-safe" where an existing group turns quantum-safe (admin and members).
- Adding someone with no key to a quantum-safe group says "<name> can't join this quantum-safe group until they update K."

### 11.7 Explainer and Help

One sheet (from the system lines, Settings "Learn More", and contact info), also added to Help:

- **What it protects:** messages, photos, voice notes, payment memos and group chats sent from now on.
- **What it doesn't:** messages sent before; who you talk to and amounts, which are public on any
  blockchain.
- **Why it's needed:** messages stay on the network forever, and future quantum computers could break
  today's encryption.
- **Cost:** a one-time fee per account and per chat. After that, messages cost the same as before.

### 11.8 Localisation and accessibility

Every string goes into all `*.lproj/Localizable.strings` in the app and the push extension. The shield
gets the label "Quantum-safe". The system lines are read as one element. Nothing relies on colour alone.

## 12. Rollout

Every phase ships on iOS first and is then ported, per the existing cross-client rule. A phase that
**sends** something new waits until every KaChat client **reads** it.

1. **Readers everywhere:** the magic, types 1 to 3, `K_self`, `pq_key` verification, the "Update KaChat to
   read this message" bubble. Nothing new is sent yet.
2. **Self-sealed data:** new `self_stash` notes and the admin recovery copy sealed with `K_self`. Safe
   once Android and Desktop read it, because the same seed may be open there.
3. **Keys:** publish `pq_key` (11.1, 11.3). Still no upgraded chats.
4. **1:1 upgrades:** setups, type-2 messages, payments, `dm`, contact info and chat UI.
5. **Groups v2:** random epoch roots, "Make Group Quantum-Safe".

Kasia isn't a KaChat client. Chats with Kasia users simply never upgrade, and that's fine.

## 13. Implementation per platform

Every K client has to make, open and check the same bytes. Researched and tried on 2026-12-08
(scratch tests only, nothing added to any app):

| Platform (oldest K supports) | X-Wing | ML-DSA-65 | Where it comes from |
|---|---|---|---|
| iPhone, iOS 26 and later | CryptoKit `XWingMLKEM768X25519` | CryptoKit `MLDSA65` | Apple, in the OS |
| iPhone, iOS 16 to 25 | K's own build of BoringSSL's `XWING_*` (13.1) | K's own build of BoringSSL's `MLDSA65_*` | Google's BoringSSL, the code Chrome uses |
| Android, minSdk 26 (Android 8) | BouncyCastle 1.83 `org.bouncycastle.pqc.crypto.xwing` | BouncyCastle 1.83 ML-DSA | Already in the app through bitcoinj 0.17.1; pin it directly (13.2) |
| K Desktop and the browser extension | `@noble/post-quantum` `ml_kem768_x25519` | `@noble/post-quantum` `ml_dsa65` | Same author as the `@noble/curves`, `hashes` and `ciphers` both already use (13.3) |

### 13.1 iOS

- **iOS 26 and later:** CryptoKit. `XWingMLKEM768X25519.PrivateKey(seedRepresentation:publicKey:)`,
  `PublicKey(rawRepresentation:)`, `publicKey.encapsulate()` returns the shared secret and the
  encapsulated ciphertext, `privateKey.decapsulate(_:)` returns a `SymmetricKey`. `MLDSA65` the same
  way. Measured on this Mac: encapsulate about 0.18 ms, decapsulate about 0.09 ms; a tampered
  ciphertext gives a different secret (implicit rejection), so the AEAD tag fails as it should.
- **iOS 16 to 25:** CryptoKit has neither, and the swift-crypto package K already ships doesn't help
  directly: on Apple platforms its `Crypto` module only re-exports CryptoKit. Its BoringSSL copy
  (`CCryptoBoringSSL`, which includes `crypto/xwing/xwing.cc`) is in K's build already, pulled in by
  grpc-swift → swift-certificates → `_CryptoExtras`, but it's an internal module of another package:
  K must not reach into it. Two ways, **decision in section 15**:
  - **(a) Recommended:** K's own small package with BoringSSL's ML-KEM, X-Wing and ML-DSA sources,
    renamed with K's own symbol prefix (as swift-crypto does with `CCryptoBoringSSL_`), so it can't
    clash with the two BoringSSL copies already linked (swift-crypto's and swift-nio-ssl's). Tried:
    swift-crypto's BoringSSL X-Wing, built for this Mac, matched CryptoKit exactly (13.4). Cost: a few
    hundred KB of code, and following BoringSSL's security fixes.
  - **(b)** mlkem-native (the ML-KEM used by AWS-LC, formally verified parts) plus CryptoKit's X25519
    (iOS 13+) and SHA3 from the same source, with the X-Wing combiner written in Swift. Smaller, but
    the combiner and ML-DSA are K's own code to get right.
- One API in K (`QuantumSafeKEM`, `QuantumSafeSigner`) picks CryptoKit when `#available(iOS 26, *)`, else
  the bundled code. Both run the shared test vectors (section 16) in the debug self-test, so a mismatch
  shows before release.
- **New code** (names indicative):
  - `QuantumSafe/QuantumSafeKeys.swift`: `K_self`, `pqSeed`, `sigSeed`, the X-Wing and ML-DSA keys.
  - `QuantumSafe/PQKeyDirectory.swift`: publish, fetch, verify, pin, cache.
  - `QuantumSafe/PQSessionStore.swift`: conversation keys per peer and `conv_id`, in the shared Keychain
    access group so the push extension can read them.
  - `KaChatCipher`: format dispatch (7.1) and the new seal and open paths.
- **Changed code:**
  - `ChatService` send paths: choose the format (6.1, 7).
  - Fetching: process setups first (7.2).
  - `GroupChatService`: v2 roots (9).
  - `KaChatNotificationService/NotificationService.swift`: read types 2 and 4 for banners. The
    extension needs no X-Wing: a setup (type 1) is opened by the app, and the banner says "New message"
    until then.
  - Settings, contact info, chat header, system lines, Review footnote, onboarding line, Help.
- **Seed access:** `K_self`, `pqSeed` and `sigSeed` need the seed bytes. Derive them once, when the
  wallet loads from the seed phrase, and keep only the derived keys in the Keychain (same protection
  class as the private key). Never put the seed in the app group.
- **Push extension:** gets conversation keys and `K_self`-derived direction keys only, never the seed,
  `pqSeed` or `sigSeed`.

### 13.2 Android

- BouncyCastle 1.83 has X-Wing (`XWingKeyPairGenerator`, `XWingPrivateKeyParameters(seed)`,
  `XWingKEMGenerator`, `XWingKEMExtractor`) and ML-DSA, in pure Java: works on Android 8 (minSdk 26).
  `KasiaCipher.kt` already uses BouncyCastle for HKDF and ChaCha20-Poly1305.
- It arrives only through bitcoinj today. Declare `org.bouncycastle:bcprov-jdk15to18:1.83` (or newer)
  directly, so a bitcoinj update can't move or drop it, and keep the `pqc.crypto.xwing` and ML-DSA
  classes in the R8 rules.
- Use BouncyCastle's lightweight API directly, not the JCA provider: Android ships its own trimmed
  "BC" provider, and the names clash.

### 13.3 K Desktop and the extension

- Add `@noble/post-quantum` (0.7.1 checked; MIT, pure JavaScript, runs in every browser and Electron).
  `ml_kem768_x25519.keygen(seed)`, `encapsulate(pk)`, `decapsulate(ct, sk)`; `ml_dsa65` for signing.
- It hasn't had an independent audit (its own review was at 0.6.1, April 2026), and JavaScript can't
  promise constant time. The hybrid design limits the damage (section 17), and where the browser offers
  ML-KEM natively (WebCrypto) Desktop can use it for the ML-KEM half later.
- Pin the exact version; update only after the shared vectors pass.

### 13.4 Cross-check (2026-12-08)

Done in the session scratchpad on this Mac; nothing was added to any repo.

- From the same 32-byte seed, CryptoKit (macOS 26), BoringSSL (swift-crypto 4.5.0's, built for this
  Mac), BouncyCastle 1.83 (Android Studio's Java) and noble 0.7.1 (Node) made the **same X-Wing public
  key** (1216 bytes).
- Each one encapsulated to that key, and every other one opened it to the same 32-byte secret: all
  twelve pairs.
- ML-DSA-65: CryptoKit and noble made the same public key (1952 bytes) from the same seed and verified
  each other's 3309-byte signatures (context "K"). BoringSSL's (K's own copy, `LocalPackages/KPostQuantum`)
  matched CryptoKit both ways on 2026-12-18. BouncyCastle's isn't tried yet.
- **The shared vectors** (2026-12-18): `QUANTUM_SAFE_VECTORS.json`, written by `QuantumSafeSelfTest`.
  K iPhone passes them on both paths (CryptoKit and K's own BoringSSL copy, 30 of 30), and noble
  opens all of them (`scripts/quantum_safe_check/check_vectors.mjs`, 18 of 18).

## 14. Later (not v1)

- **ML-DSA beyond the key record:** sign group roots and key resets with the account's ML-DSA key too.
  Not needed for secrecy (group roots already travel sealed under conversation keys), only so a
  forged Schnorr signature can't pass for an admin action after quantum computers exist. (The ML-DSA
  key itself is v1 now, section 5.1.)
- **Periodic re-key:** a fresh setup every N messages limits the damage of a stolen phone. It's not needed
  for the harvest problem itself.
- **Backup envelope v2** (4.1).
- **Native ML-KEM in browsers** for Desktop and the extension, when WebCrypto offers it (13.3).

## 15. Decisions for the owner

1. **Existing accounts:** ask once with the sheet in 11.1 (recommended, because it spends a small fee),
   or turn on silently like new accounts?
2. ~~iOS 16 to 25: require iOS 26 in v1, or bundle an X-Wing library?~~ **Settled by the 2026-12-08
   research: every supported iOS publishes and upgrades.** What's left: for iOS 16 to 25, K's own
   renamed BoringSSL build (13.1 (a), recommended: one source for X-Wing and ML-DSA, already proven to
   match CryptoKit), or mlkem-native with a Swift combiner (13.1 (b))?
3. **Upgrade trigger:** automatic on the next message (recommended), or an explicit "Upgrade chat"
   button?
4. **Groups:** admin taps "Make Group Quantum-Safe" (recommended, because it shows a cost), or upgrade
   automatically when all members are ready?
5. **Header shield:** show it on upgraded chats (recommended), or only in contact info?
6. **Order:** iOS phases 1 and 2 first and Android next (recommended), or wait to ship each phase on all
   clients together?
7. **noble on Desktop and the extension:** ship on `@noble/post-quantum` as it is (recommended: the
   hybrid keeps today's protection if it has a bug, and it's the only maintained pure-JS X-Wing), or
   wait for an independent audit?
8. **ML-DSA in the first key record:** yes (recommended: about 0.014 KAS more, once per account, and
   it's the only way key changes stay trustworthy after quantum computers exist), or X-Wing only?

## 16. Testing

- Test vectors for `K_self`, `pqSeed`, `sigSeed`, the X-Wing and ML-DSA-65 public keys from fixed
  seeds, a fixed setup (`ct` opened to a known `ss_x`), `conv_id`, `CK`, `K_dir` and a full `pq_key`
  record, in one file shared by every client's repo, with the X-Wing draft version it was made from.
  Each client runs them in its own tests, and iOS in a debug self-test, as `KaspaGiftSelfTest` does.
- Two simulators (A on iOS 26, B on iOS 16 or 17, each side's X-Wing library in use): setup, replies both ways, photos, voice, payments,
  `payment_notice`, `dm` first contact through Message Requests.
- A restores the seed on a fresh device and reads everything, including its own sends (the wrap).
  The same for B (decapsulation, then the type-4 wrap).
- A third device with B's seed reads the chat after B's first reply, with symmetric crypto only.
- Cross-client: an iPhone, an Android 8 phone, K Desktop and the extension start setups to each other
  and read each other's replies; each publishes a key the others accept, and a forged key change
  (bad `prev_qsig`) is refused by all of them.
- Both start at once (6.4); a key change (5.3); a forged record with a bad signature (ignored).
- An old app build shows "Update KaChat to read this message"; old messages still read.
- Low balance: the plain message still goes, and the upgrade waits.
- Push banners for type 2; Message Requests banners unchanged.
- Groups: v2 root, a restored admin, adding a member with no key, a member on an old client.
- Fees on testnet against section 10.

## 17. Risks (2026-12-08)

1. **The iOS 16 to 25 build is the biggest piece of work.** K's own copy of BoringSSL's code, renamed so
   it can't clash with the two copies already linked, kept up to date with BoringSSL's security fixes.
   Well-trodden (swift-crypto and swift-nio-ssl do exactly this), but real engineering and a few
   hundred KB.
2. **noble isn't independently audited**, and JavaScript isn't constant-time. A bug in its ML-KEM still
   leaves X25519 and secp256k1 as strong as today (the hybrid needs both halves broken). A side channel
   needs code running on the same machine.
3. **X-Wing is still an IETF draft.** All four libraries implement the same version today. Pin it: the
   shared vectors record the draft version, and no client updates its library without passing them. A
   changed final standard would be a new record version (`v = 2`), never a silent change.
4. **Every client must read before any client sends.** Otherwise people, or the same person on another
   device, see "Update K to read this message". Phase 1 (12) is readers only for this reason.
5. **BouncyCastle on Android comes through bitcoinj today.** Pin it directly (13.2).
6. **The key record costs about 0.018 KAS once**, most of it the ML-DSA key and signature. Cheaper
   without ML-DSA, but then key changes can be forged once Schnorr falls (5.3).
7. **What it can't fix:** messages already on chain; metadata (who, when, amounts); group keys already
   sent the old way, until each group upgrades (9); and anyone holding the words, who reads everything
   (the seed is the root of every key here, by design, so restore works).
8. **An account that never publishes** before quantum computers exist could have a first key record
   forged for it (5.3). Publishing on by default for new accounts, and the one-time sheet for existing
   ones, keep that window small.
9. **Two setups at once, a missed setup, a reset key:** handled by 6.4, 7.2 and 5.3, and each needs a
   test (16); these are the paths most likely to differ between clients.

