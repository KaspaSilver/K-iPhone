# kUSDT on quantum-resistant addresses: a request from K

**From:** K (the Kaspa chat, payments and wallet app)
**To:** Trestly (kUSDT, KasPool, `kusdt-open`)
**Date:** 2026-11-28

## The short version

K users can keep their Kaspa on quantum-resistant addresses. They can't hold, receive or trade
kUSDT on them, because kUSDT today is only ever owned by a plain Schnorr key. The KCC-2 standard
already has a P2SH owner scheme (`0x03`), so this looks possible at the protocol level. We'd like
to know whether Trestly can support it in the API, the token rules and the wallet/pool code. If it
can, we'll build K's side.

## What a quantum-resistant address is in K

- KIP-22 addresses, derived at `m/22'/111111'/0'/0/<index>`.
- The address is the **P2SH of the redeem script `<32-byte x-only key> OP_CHECKSIG`**
  (`0x20 <key> 0xac`), so the chain only shows a hash of the key until the address first spends.
  Someone with a future quantum computer reading addresses learns nothing they can attack.
- Spending pushes `<Schnorr signature> <redeem script>`, which reveals the key. So K never leaves
  change on a quantum address it spends from: change goes to a fresh quantum address.
- Our Cold Storage (KasSigner hardware, v1.1) uses the same scheme and path for its KCC-3
  addresses, so the same support would cover hardware-held funds too.

## What K does with kUSDT today

- K holds, shows, sends and trades kUSDT only for **owner scheme `0x00` (P2PK Schnorr)**: the
  account's Chatting Address and its regular addresses.
- Balances come from your API (`GET /tokens?owner=`), and each coin is checked against the node:
  the outpoint exists, its script is the one recomputed from the state with the pinned KCC20
  template (SHA-256 of prefix and suffix `e87405ef…97137`), and it carries kUSDT's covenant id.
- Trades run through your own pinned `kusdt-wallet.js` (`prepare`, then `execute` on the user's
  approval), handed `{ network, address, ownerHex, apiUrl }` where `ownerHex` is the address's
  x-only key.
- A quantum address can't be picked anywhere kUSDT is involved. K's screens list it with a note
  saying kUSDT can't be held there.

## What we'd need from Trestly

1. **The ownership rule for scheme `0x03`.** For a coin whose owner scheme is `0x03`:
   - What exactly is the 32-byte owner? Is it the hash in the P2SH address, meaning BLAKE2b-256 of
     the redeem script?
   - What must a transaction contain to spend the coin under the KCC20 template? For example, an
     input from that P2SH address, unlocked with its redeem script and signature, in the same
     transaction?
   - Does the deployed template already allow this on mainnet (kUSDT covenant
     `50b3477e…513fd3`) and testnet-10 (`a1d9fd13…f2c2fb`)?
2. **The API.** `GET /tokens?owner=` answering for a P2SH address (`kaspa:p…`), listing its
   scheme-`0x03` coins, the same way it lists coins for key addresses today.
3. **The wallet code (`kusdt-wallet.js`).** Accept a wallet whose owner is scheme `0x03`. That
   means taking the redeem script alongside the owner, building and signing P2SH inputs
   (`<sig> <redeem>`, Schnorr over the x-only key), funding fees and each coin's 1.5 KAS from those
   inputs, and pricing the larger signature script (about 101 bytes per input).
4. **Outputs to a different owner.** Spending from a quantum address reveals its key, so its kUSDT
   and KAS change should be able to land on a **fresh** quantum address instead of the one that
   spent. Today K's trades and sends put everything back on the same address. A "send results to"
   owner (and address) in `prepare` / `execute` and in transfers would cover this.
5. **The pool.** Confirm KasPool trades (`kusdt_swap`) accept a scheme-`0x03` trader, both paying in
   and receiving.
6. **Receiving.** Confirm any wallet can send kUSDT to a P2SH owner, so people can pay a K user's
   quantum address.
7. **Test vectors on testnet-10.** A scheme-`0x03` coin: its state bytes, redeem script, locking
   script, and a signed spend. K can then pin and check them as it does with your other code.

## What K would do once it's supported

- Show kUSDT on quantum addresses in Manage kUSDT and the balance card, verified on the node as
  today.
- Let Send, Swap (Sell Kaspa for kUSDT, Buy Kaspa with kUSDT) and Buy kUSDT use a quantum address.
  Results would go to a fresh quantum address, never back onto the one whose key was just revealed.
- Hand your code the redeem script and sign the P2SH inputs, as K already does for KAS from quantum
  addresses.
- Cover KasSigner-held quantum addresses through the same path.

## Questions for you

- Is this on your roadmap, and is any of it already supported that we've missed?
- Would you rather keep a quantum owner as P2SH (`0x03`), or is a different scheme planned for
  post-quantum ownership?
- Any limits we should plan for, such as the number of coins per spend, mass, or pool rules?

Thanks. We're happy to test on testnet-10 as soon as anything is ready.
