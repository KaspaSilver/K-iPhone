# Importing a Kaspium seed: coins K doesn't find

**Status:** built on iPhone 2026-12-28 (`KaChat/Services/OtherWalletFunds.swift`, `KaChat/Views/Contacts/OtherWalletViews.swift`):
steps 1 to 5 below. K-Android and K-Desktop still have the gap. "What K's import does today" describes K before this.

How it was built, where it differs from the suggestion:

- The move goes to a fresh **quantum-protected** address, through the usual Review (every address, the fee, swipe up).
- An address counts as used when the REST API's history **or** a node's coins say so. History alone isn't enough: on testnet it
  missed four funded addresses.
- The import itself still opens one address and never waits for this search. K asks after it, and on every pull down of Wallet while there is any; Manage Addresses keeps a card.
- Not built: the line by the recovery phrase ("The same gap in reverse").
- Checked on testnet-10: the addresses of all six chains against a separate derivation, the search, the import screen, the
  question after it, and moves from `/0/<i>`, `/1/<i>` and both `972` chains. Not checked: a seed made in Kaspium itself, a
  passphrase, a move of more than 80 coins, mainnet coins.
**Applies to:** K on iPhone (this repo), and the same import code in K-Android and K-Desktop.

## The short version

Import a seed phrase from Kaspium (or any wallet that works like it) and K can show 0 KAS, or only
part of the balance, even though the coins are all there. Kaspium spreads one seed's coins over many
addresses, including **change addresses**, and K's import only looks at some of them. Nothing is lost:
the coins are still under the same seed and Kaspium still sees them. But someone moving to K will
think they are gone.

K's import screen names Kaspium as a "Standard Kaspa wallet", so people expect the full balance.

## How Kaspium uses addresses

Read from `azbuky/kaspium_wallet` (v1.3.0, 2026-08-21):

- An HD wallet on `m/44'/111111'/0'` with two chains (`lib/kaspa/wallet_service/wallet.dart`):
  - **receive:** `m/44'/111111'/0'/0/<i>`
  - **change:** `m/44'/111111'/0'/1/<i>`
- **Every send puts its change on the next unused change address**
  (`WalletAddressNotifier.changeAddress` → `_change.nextUnusedIndex`, used by `UIUtil` when it builds
  the send). **Compound** sends everything to a change address as well.
- **The receive address moves on** to the next unused one once it has been paid
  (`receiveAddress` = `_receive.nextUnusedAddress`).
- Address discovery walks both chains with a **gap limit of 30**
  (`lib/wallet_address/address_discovery/address_discovery.dart`, `kGapLimit`).
- Wallet types: **Schnorr** (the default), **ECDSA**, and **legacy** (`m/44'/972/0'/<chain>'/<i>'`,
  KDX style). An optional **BIP39 passphrase** is supported.

So after a single send from Kaspium, most of the balance usually sits on `/1/0`.

## What K's import does today

- `WalletManager.findImportAccounts(words:passphrase:)` derives candidates for every
  `WalletSourceFamily` over `importSearchDepth`:
  - `kaspaStandard`: `m/44'/111111'/0'/0/0` to `/0/49` (**receive chain only**)
  - `kaspaLegacy972`, `oneKey`: 20 addresses
  - `chainge`: 1 address
- It asks the node for their UTXOs and history, ranks them, and the import opens **one address** as
  the account (`PassphraseOptionView` shows what it found, `foundAddresses`).
- **No change address (`m/44'/111111'/0'/1/<i>`) is ever derived** in the account flow. Only the
  multisig and Cold Storage code uses a change chain.
- Discover Addresses (`ManageAddressesView` pull-down, `WalletManager.discoverSpendingAddresses`)
  walks K's **own** spending chain, `m/44'/111111'/1'/0/<i>`, which other wallets never use.

K-Android (`WalletSourceFamily.kt`, `WalletService.findImportAccounts`) and K-Desktop
(`engine/wallet.js`, `sourceFamilyImportSearchDepth`, `deriveIdentityAddressRange`) do the same.

## The gaps

1. **Change addresses are never found.** This is the big one and it is normal, not rare. Example:
   100 KAS arrives on `/0/0`, the person sends 10 KAS from Kaspium, about 90 KAS moves to `/1/0`. In
   K, `/0/0` has history and 0 KAS.
2. **Only one address counts.** Coins on `/0/0`, `/0/1` and `/0/2` are listed during import, but the
   account opens one of them and shows only its balance.
3. **ECDSA wallets aren't found at all.** No `WalletSourceFamily` derives ECDSA addresses. Only
   people who picked ECDSA in Kaspium are affected.
4. **Edge cases:** more than 50 used receive addresses (the fixed depth stops at 49), and change on
   legacy (`m/44'/972/0'/1'/<i>'`) wallets.

## Should K close it?

Yes, at import, without changing how K works. K's own model is clean and should stay as it is:

- one Chatting Address, `m/44'/111111'/0'/0/0` (or the one import picked);
- new funds go to fresh spending addresses on `m/44'/111111'/1'/0/<i>`;
- change from a send goes back to the address it was sent from.

Making Kaspium's change chain part of K's ongoing wallet would mean watching a second set of
addresses forever, for coins that only exist because of another wallet's habits. The better fix is to
**find those coins once and move them into K**.

## Suggested fix

### 1. Search wider at import

In `findImportAccounts`, for `kaspaStandard`:

- also derive the **change chain**, `m/44'/111111'/0'/1/<i>`;
- on both chains, replace the fixed `0..<50` with a **gap-limit walk**: keep going until 20 to 30 addresses
  in a row have no history (Kaspium uses 30), with a hard cap so a broken node can't make it run
  forever;
- keep asking the node in batches, as `getUtxosByAddresses` already does.

Change addresses are **never** offered as the account's Chatting Address. They only hold coins to
bring in.

For `kaspaLegacy972`, the same for `m/44'/972/0'/1'/<i>'` (hardened, like its receive chain).

### 2. Say what turned up

Next to the address the import opens, in K's own words, for example:

> This seed also has **90 KAS on 3 other addresses**, likely from the wallet you used before.
> **Move them to this account**

Show the total and the number of addresses. A row per address can sit behind a "Show addresses" tap.

### 3. One tap to move them in

A send that spends every UTXO found on those addresses into the account's own address (or a fresh
spending address, as K does for received funds):

- signed with each address's key from the seed, derived only for the send and then zeroed out, as
  the rest of `WalletManager` does;
- **show the fee before sending**;
- if there are too many UTXOs for one transaction's mass limit, split the send into several and say
  so ("2 sends");
- dust that costs more in fees than it is worth stays where it is, and the screen says so;
- never automatic: it is the person's choice (see the trade-offs below).

After the move, everything is in K's normal model and nothing extra has to be watched.

### 4. The same search in Discover Addresses

Someone who skipped the move at import, or got paid on an old Kaspium address later, should be able
to find those coins again. Pulling down in Manage Addresses could also run step 1 on
`m/44'/111111'/0'/0/<i>` and `/1/<i>` (not just K's spending chain) and offer the same move.

### 5. ECDSA: detect and explain

At least derive the ECDSA address for `/0/0` and `/1/0` (address version 1, `kaspa:qyp…`). If it has
history, say clearly that the seed is an ECDSA wallet and K can't import its coins, so the person
knows to move them from Kaspium first. Full ECDSA signing is a bigger feature and can wait.

## Trade-offs of the move

- It costs a small network fee.
- It links those addresses together on chain in one transaction. They already belong to one seed,
  but a combined send makes that public.

Both are why it must be a choice the person makes, with the fee shown first.

## The same gap in reverse

K's fresh spending addresses (`m/44'/111111'/1'/0/<i>`) are invisible to Kaspium, KasWare and other
standard wallets: they only look at `m/44'/111111'/0'`. A K user who imports their words elsewhere sees
only the Chatting Address's balance. That is not a reason to change K's model, but it is worth a short
line wherever K shows the recovery phrase, for example: "Other wallets may only show the balance of
your Chatting Address. Move your KAS there first if you switch."

## Until it's built: what to tell people

To move everything from Kaspium to K today, send the **full balance** from Kaspium to the address K
opened. A send of everything leaves no change behind.

## How to check it once built

Use a test seed in Kaspium:

1. Receive to `/0/0`, then send part of it away from Kaspium, so change lands on `/1/0`.
2. Receive again, so a second receive address (`/0/1`) gets used.
3. Import the words in K. It should open `/0/0`, report the coins on `/1/0` and `/0/1` with the right
   total, and move them in with one tap, showing the fee first.
4. Do the same with a passphrase on the seed, with an ECDSA Kaspium wallet (expect the explanation,
   not an import), and with a seed that has only K's own addresses (expect no change: nothing extra
   found).
