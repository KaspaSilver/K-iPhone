# Quantum-safe private chats: build plan

Status: **built, on main, sending on, mainnet and testnet** (owner, 2026-12-19: "Finish building everything. Also go ahead
and start this on mainnet."). Steps 1 to 5 are done; 1:1 and group chats were tried live on mainnet with two simulators.
Since the merge: gift request notes go to a quantum-safe version 2 pot (`contracts/gift_request_pot_v2.sil`, CLAUDE.md),
group fee estimates count the boxes, and the push extension rings a gift request box rather than silencing it. The whole-
app audit of 2026-12-19 (AUDIT_2026-12-19.md) changed how keys are kept and trusted: see CLAUDE.md. Sending is on ahead of K Android, K Desktop and the extension reading the new messages (the owner's call,
replacing decision 3 below): until they do, a quantum-safe message is "[Encrypted message]" there, the same person's other
devices included. A chat only turns quantum-safe with someone whose updated iPhone K published a key record.

What's built, by file (all under `KaChat/Services/QuantumSafe/` unless named):
- `QuantumSafeCrypto` (X-Wing, ML-DSA-65: CryptoKit on iOS 26, `LocalPackages/KPostQuantum` below), `QuantumSafeKeys` (from
  the words), `QuantumSafeAccount` (the signed-in account's), `QuantumSafeCipher` (types 1 to 3), `QuantumSafeKeyRecord`.
- Reading: `QuantumSafeReader`, used by every 1:1 decrypt in `ChatService+Decryption` (`openSealed`, `openSealedSent`) and
  `PushNotificationManager`; `QuantumSafeChatKeyStore` (Keychain, shared with the extension); the extension's own
  `KaChatNotificationService/NotificationQuantumSafe.swift`; `ChatService+QuantumSafe` fetches a chat again when a setup's
  key arrives after messages that needed it.
- Sending (`QuantumSafe.sends`, on; `KACHAT_PQ_SENDS=0` turns it off in debug builds): `QuantumSafeKeyDirectory` (others' keys, pinned;
  publishing your own, once), `QuantumSafeSealing` (inside the builder's one sealing point, so texts, media, edits,
  reactions, notices and payment records all follow), the setup offer around a text send in `sendMessageInternal`.
- What people see (`Views/Chat/QuantumSafeViews.swift`, all 19 languages): the shield beside the name in a quantum-safe
  chat's header; "Messages from here on are quantum-safe" above its first quantum-safe message; a held message's
  Quantum-Safe row (texts, links, photos, voice notes); User Info's Encryption row (Quantum-Safe, Quantum-Safe From Your
  Next Message, Standard); Settings > Account > Quantum-Safe Chats (whether your key is out, how many chats are
  protected, how it works), also in Help & About. Which messages were quantum-safe is `QuantumSafeLedger` (txids, a file
  per account, filled from the sealed bytes as messages are opened and sent, so a restored phone fills it again).
- Also: notes to yourself (`saved_handshake`, contact notes) are sealed with the self key (type 3); Delete Account removes
  the chat keys, the ledger and the published flag; a message from someone asks their key again (`forgetNone`).
- Reset Quantum-Safe Key is left out: every key comes from the words, so whoever could use a reset key could work it out
  too. A phone someone took means moving to a new account, as for the chatting key.
- **Groups** (owner, 2026-12-19: "Should be automatic. Refuse."; QUANTUM_SAFE_CHATS.md section 9 as built): a group is
  quantum-safe while its current epoch's keys went out the new way (`QuantumSafeGroupEpochs`, per account). Every control
  message of such a group goes through `GroupChatService.sendControlPayload(group:)`: a box (type 4) to each member's
  published key, the admin's own copy self-sealed (type 3), no epoch notice; its roots are random, never from the seed.
  New groups are quantum-safe when every member has a key; the admin's other groups turn so by themselves once every
  member has one (`upgradeGroupsToQuantumSafeIfReady`, on the catch-up, a new epoch); a quantum-safe group refuses
  anyone without one (`quantumSafeEpochDecision`). Reading opens the box in `handleIncomingControlMessage`. Group
  Info's Encryption row; the line where it starts. The extension can't open a box: one from someone who isn't the admin
  of a group held here rings a nameless invite.
- Checks: `QuantumSafeSelfTest` (`KACHAT_PQ_TEST=1`: 58 checks on both crypto paths), `QUANTUM_SAFE_VECTORS.json`,
  `scripts/quantum_safe_check/check_vectors.mjs` (noble, 20 of 20), the package's own tests
  against CryptoKit (`swift test` in `LocalPackages/KPostQuantum`). The design, with the formats, sizes and tests, is
[QUANTUM_SAFE_CHATS.md](QUANTUM_SAFE_CHATS.md) (2026-12-08). This file says what gets built, in
what order, and what the owner decides first. Groups came after 1:1 chats, on the same branch (above).

## What the owner asked for

1. **Seamless.** Nobody taps anything. The next text message someone sends in a private chat starts
   the protected conversation, and everything after it in that chat, both ways, is protected.
2. **Every device of an account reads everything**, its own sends included, and a seed restored on a
   new phone reads the whole chat back from the chain.
3. **Every device K supports today**: iPhones on iOS 16 and later, Android 8 and later, K Desktop and
   the browser extension.

## How it meets them

**Seamless.** Each account puts one public key record on chain by itself (a self-send of about
0.018 KAS, once, with no screen). When you send a text to someone whose record is on chain, K adds a
one-time setup to that text (about 1.2 KB, about 0.003 KAS more, once per chat). From then on every
message in that chat (texts, photos, voice notes, payment memos, payment notices, edits, reactions,
replies) is sealed with the chat's new key, and each one costs slightly *less* than today. If the
setup can't be paid for right then, the text goes the old way and the next one tries again: sending
is never blocked.

Only a **text** starts it (owner's words): a photo or a voice note already fills its transaction, so
a setup on it could push it over the fee cap. Once the chat is protected, photos and voice are too.

**Every device reads it.** Every new key comes from the seed (words plus passphrase), never from the
chatting key, which a quantum computer could work out from the chatting address. The sender puts a
copy of the chat key on chain sealed to itself, and the other side's devices open the setup with their
own key, so any device with the words gets the chat key from the chain alone. Old messages stay as they are and still
read.

**Every supported device.** iOS 26 has the needed cryptography built in (CryptoKit). iOS 16 to 25
doesn't, so K carries its own copy of Google's BoringSSL code for it (the code Chrome uses), with
names of its own so it can't clash with the two copies already in the app. Android uses BouncyCastle,
Desktop and the extension `@noble/post-quantum`. On 2026-12-08 all four were tried and made the same
bytes from the same words.

**The catch, and how the rollout handles it.** An app that isn't updated can't read a protected
message: it shows "[Encrypted message]". That includes the same person's other devices (their iPhone
updated, their Android not). So:

- K only starts a protected chat with someone who has a key record on chain, and only updated apps
  publish one. A contact on an old K, or on Kasia, simply stays on today's encryption.
- **Reading ships before sending**: the first release on every platform reads the new messages but
  sends none. Sending turns on in a later release, once Android, Desktop and the extension read too.
  One switch in the code (`QuantumSafe.sends`) holds it.

## What gets built on iOS, in order

Each step builds on its own and is checked before the next.

### 1. The cryptography (no change anyone can see)
- A small local package, `KPostQuantum`: BoringSSL's ML-KEM, X-Wing, ML-DSA and the SHA-3 they need,
  every symbol renamed with K's own prefix.
- `QuantumSafeKEM` and `QuantumSafeSigner`: CryptoKit on iOS 26, the package below that. A debug
  launch flag (`KACHAT_PQ_BUNDLED=1`) makes iOS 26 use the package too, so both are tested on the
  simulators here (only the iOS 26 runtime is installed).
- **Shared test vectors**: one file every client's repo carries: keys from fixed words, a fixed setup,
  the chat key, both directions' keys, a full key record. A debug self-test runs them
  (`QuantumSafeSelfTest`, like `KaspaGiftSelfTest`), on both paths.

### 2. Keys from the seed
- When an account loads its words (sign-in, import, create), K derives the self key, the X-Wing seed
  and the ML-DSA seed, and keeps only those in the Keychain, as the private key is kept. An account
  already signed in gets them the next time its words are read.
- The push extension gets the chat keys only (below), never the seed or these.
- Log Out keeps them like the other keys; Delete Account removes them. Wallet-only accounts have none.

### 3. Reading (release 1 on every platform)
- `KasiaCipher` tells the formats apart by their first bytes (`0xFF 'K' 'Q'` and a type), opens the
  new ones and falls back to today's for anything else.
- The three new types: setup (1), message (2), self-sealed (3). (A fourth, the first reply carrying a copy
  of the chat key, was dropped: every supported device can open the setup itself.)
- `PQSessionStore`: each chat's key(s), by contact and conversation id, in the shared Keychain group
  so the push extension can read them.
- Fetching handles setups and copies before messages; a message whose key hasn't been fetched yet
  waits as "Waiting for keys…" and is retried, never counted as unreadable.
- A message type this K doesn't know shows "Update K to read this message".
- Push extension: opens type 2 messages for the banner; a setup says "New message" until the
  app opens it.
- `PQKeyDirectory`: reads, checks (both signatures, the sender is the address) and pins others' key
  records. The indexer already stores any self-stash scope, so `pq_key` needs nothing new there;
  a REST read of the address's history is the fallback.

### 4. Sending (built now, switched off until the other platforms read)
- Publishing your own key record: once per account, silent, after the chatting address holds enough
  Kaspa, retried at each launch; never when one is already on chain (a second phone, a restore).
- The setup on the next text, then type 2 for everything in that chat. Both started at once: the one first on chain wins, both still read.
- Read-back of your own protected sends on every device.
- Payment memos and notices (`pay`, `payment_notice`), first-contact messages (`dm`, Message Requests
  unchanged), edits, reactions, replies, voice parts, photo parts, kUSDT notices.
- `saved_handshake` and contact notes sealed with the self key (type 3).
- Never back: once a chat is protected, K never sends that contact a plain message again.

### 5. What people see (all 19 languages)
- A small shield beside the name in a protected chat's header.
- A line where it starts, on both sides: "Messages from here on are quantum-safe", tap to learn more.
- A held message's menu says Quantum-safe or Standard; User Info has an Encryption row.
- Settings > Account > Quantum-Safe Chats: on by default, whether your key is out, how many chats are
  protected, and Reset Quantum-Safe Key (Face ID, for a phone you think someone took).
- A line in Help & About.

### 6. Checking it
- The self-test, on both paths. Two simulators on testnet-10, one forced to the bundled path: setup,
  replies both ways, photos, voice, payments, notices, a first contact through Message Requests.
- The words imported on a third simulator: reads every message, its own sends too.
- Both starting at once; a forged key record (ignored); low balance (the text still goes).
- An older K build on a simulator: still reads old messages, and nobody sends it new ones.
- Fees on testnet against the design's numbers.

## The other platforms

Each gets a handoff file in its own repo (formats, vectors, what to show), written here, never their
code. Their **reading** release has to be out before iOS turns sending on. Those sessions do the work
when the owner tells them.

What a reader needs, on every client (QUANTUM_SAFE_CHATS.md is the contract, `QUANTUM_SAFE_VECTORS.json` the bytes):
1. Keys from the words: `root`, `selfKey`, `kemSeed(0)` (section 4), on the account's chatting address.
2. Wherever a 1:1 message, payment record or self-stash note is opened today: bytes starting `FF 4B 51` are type 1, 2 or 3;
   anything else, or one that fails to open, is opened the old way.
3. Type 1 (setup), from the other side: X-Wing decapsulation with `kemSeed(kid)`, plus today's ECDH with their chatting
   key, gives the chat key. From this account (another device): the chat key is in its `wrap`, under `selfKey`. Keep
   every chat key by its 8-byte conversation id.
4. Type 2: the chat key its conversation id names; try the other side's direction key, then your own.
5. A type 2 whose chat key isn't known yet waits, and is read again once its setup is.
6. Push banners: type 2 only (the extension keeps the chat keys); a setup's banner stays generic.
Android: BouncyCastle 1.83's X-Wing and ML-DSA (section 13.2). Desktop and the extension: `@noble/post-quantum` 0.7.1,
which already opens every vector (`scripts/quantum_safe_check/check_vectors.mjs` is most of a reader).

## Decisions for the owner

1. **Existing accounts' key record**: published silently like new accounts (recommended, it's what
   "seamless" means; about 0.018 KAS once), or one sheet asking first?
2. **iOS 16 to 25**: K's own renamed BoringSSL (recommended: proven to match CryptoKit), or
   mlkem-native with K's own X-Wing code (smaller, more of K's own crypto to get right)?
3. **Rollout**: reading first on every platform, sending in a later release (recommended), or iOS
   sends as soon as it's done (anyone on another platform, or an old K, sees "[Encrypted message]")?
4. **Branch**: its own branch off 5.6, merged when done (recommended: it's weeks of work and touches
   every 1:1 path), or straight on 5.6?
