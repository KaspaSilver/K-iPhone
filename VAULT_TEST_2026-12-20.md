# Timed and Inheritance Vaults: three-device test, testnet-10, 2026-12-20

K iPhone (main 9ca47639, simulator), K Android (5.6 fda61bb9, emulator), K Desktop (5.6 (21) 048df3b, dev server).
Accounts: iPhone A `kaspatest:qruzmsp8…3nwcfw`, Desktop D `kaspatest:qqevaugz…zkh0`, Android N `kaspatest:qz9xfrpn…vtyag`.
Every result below was checked on chain (api-tn10.kaspa.org).

## Self-tests

| App | Result |
|---|---|
| iPhone | WaitingPeriodSelfTest all true; scripts/vault_check 233 of 233; InheritanceSelfTest all true; scripts/inheritance_check 152 of 152 |
| Desktop | test-timed-vault 16, test-inheritance-vault 19, test-waiting-period 12, both UI suites (12, 16): all pass |
| Android | VaultTest 13 (1 skipped), InheritanceTest 18 (1 skipped): no failures. Its checked-in silverc vectors equal silverc's output today |

Covenant key names are `mainnet:` / `testnet2:` on all three.

## What worked, across devices

Timed Vaults
- Made on all three (quantum payer), 10-minute wait, Add Kaspa from a non-Chatting address (Chatting Address correctly not offered).
- Desktop: withdrawal to iPhone went through after its wait (09:59:42, 4.997454). Put Back in Vault. Speed Up with the Recovery Phrase to Android (10:02:09). I Lost My Recovery Phrase: whole vault to Android (10:04:01). Reset: 36 of 36, backup back to a fresh quantum address.
- Android: Cancel > Send to Safe Address with the Recovery Phrase. I Lost My Recovery Phrase: vault and Safe Address to Desktop (10:23:55). Reset: 36 of 36.
- iPhone: Speed Up with the Recovery Phrase to Desktop (10:34:00).

Inheritance Vaults (5-minute testnet vaults)
- iPhone's vault left to Desktop: Desktop found it under Left to You from the Trusted Address alone, then Claimed it (10:12:26).
- Android's vault left to iPhone: iPhone found it; Android Checked In (end 10:22 -> 10:25), iPhone saw the new end, then Claimed it (10:28:12).
- Desktop's vault: End Early sent it to its Reset Address, the iPhone (10:22:36).

## Findings

### Android
1. **High: a Timed Vault can't be made with a regular-address payer.** The backup payment is refused every time: "The network fee is now 0.00205803 TKAS, more than the Review showed." Log: `Send would pay 205803 sompi, the Review showed 204703` (1,100 over; margin 1,000). Try Again repeats it. A quantum payer works. The ordinary Send Review for the same address prices 205,803 correctly, so it's the vault's own estimate: `WaitingPeriodManager.leastFee` (~line 3057). Lead: when a regular source is emptied, its change went to a fresh *quantum* address (Address #3 `pzd0wll2…`), but `leastFee` prices regular change (`STANDARD_SCRIPT_LEN`). Inheritance setup pays through the same helper, so check it too.
2. Low: the Failed screen offers only Try Again; the system Back does nothing there.

### Desktop
3. Medium: the first vault **Send** right after Add Kaspa opens a screen titled "Add Kaspa" with To set to the vault's own address ("Consolidating This Address") and Continue disabled. Cancel and Send again is clean.
4. Low: the Timed Vault backup's network fee is 0.3757 TKAS on Desktop, against 0.0753 on iPhone and Android for the same 36 transactions (5x).
5. Low: "Some transactions didn't go out. What didn't go is still where it was." shows while the backup is still sending (it ends 35 of 35, Done).
6. Low: "Start a New Timed Vault?" after a reset: Create a Timed Vault and Not Now are squashed into thin bars.
7. Low: Left to You's countdown sat at "3 seconds" past the end before switching to the network-clock note; Covenants briefly listed Timed Vaults as 35 TKAS (30 + the 5 on hold) while a hold was being made.

### iPhone
8. Low: Left to You didn't appear on pull to refresh; it did when the screen was opened again.
9. Question: after its vault was claimed, the owner's card reads "0 TKAS · Add Kaspa to start" with Receive enabled. Intended?

## Same words on two devices (13:20-13:42)

Desktop's test account (`kaspatest:qqevaugz…zkh0`) imported on the iPhone from its 24 words. iPhone and Desktop then ran the same account.

What carried over:
- **Restore:** with nothing typed but the words, the iPhone found the account's Inheritance Vault (5 minutes, Trusted Address Android) and its funded spending addresses #4 and #6.
- **Inheritance Vault:**
  - The iPhone deposited 2 TKAS, and Desktop showed it with the right end time.
  - Desktop Checked In (end 1:31 -> 1:33 PM), and the iPhone showed the new end.
  - The iPhone's End Early spent from the address Desktop's check-in had moved it to, and Desktop went to 0 TKAS.
- **Timed Vault:**
  - Made on the iPhone (backup 35 of 35, marker, 10-minute wait). Desktop found it with Scan for Past Vaults, and both show the same deposit address.
  - The iPhone deposited 5 TKAS, and Desktop showed 5 TKAS.
  - Desktop sent 2 TKAS on hold to Android. The iPhone showed it, with "This wasn't started on this phone" and the red dot on Wallet.
  - The iPhone put it back in the vault, and Desktop dropped the hold and showed 4.994295 TKAS.

Findings from this part:
10. **iPhone, Medium: an open Receive sheet keeps a vault address another device has moved off.** The iPhone's Receive stayed on screen after its own deposit (the Done screen goes back to it).
    - Inheritance Vault: after Desktop's Check In it still showed `pr5sty…` with "ends 1:31 PM", while the balance above it updated. Once that time passes, Kaspa sent there is the heir's to claim at once.
    - Timed Vault: after Desktop's withdrawal it still showed `prkexa…`, which was then used and empty. The contract refuses new deposits there.
    - Add Kaspa from that sheet also uses the address worked out when the sheet opened. The 5-minute testnet vault's deposit landed with about 3 minutes left.
11. **Desktop, Medium: Desktop doesn't see addresses the other device created.** After the iPhone's sends, the account's Kaspa sat on Addresses #8, #9 and #10, made on the iPhone. Desktop's Add Kaspa said "None of your addresses hold Kaspa", although its top bar showed the Chatting Address's 42.9 TKAS.
12. **Desktop, Low: a vault made elsewhere isn't found when the screen opens.** It needed Scan for Past Vaults; opening Timed Vaults showed the intro.
13. **Desktop, Low: an open screen doesn't follow another device's changes.** After the iPhone's End Early, Desktop's open Inheritance screen kept showing 1.997305 TKAS and a live countdown for about two minutes, and still did after one reopen. The iPhone followed Desktop's check-in within seconds.
14. Desktop's finding 3 (the stuck "Add Kaspa" screen on the first Send) happened again. Covenants also briefly showed Timed Vaults at 7 TKAS (5 + the 2 being put on hold), as in finding 7.

## Fixes and retest (14:00-14:30)

Fixed, nothing committed:
- **iPhone** (`MoneyRulesViews.swift`, `InheritanceViews.swift`, `WaitingPeriodManager.swift`, `InheritanceManager.swift`):
  - #10: a vault's Receive sheet works its address out again when the vault moves on (Timed: its address index or balance; Inheritance: where its Kaspa sits, or the shown end passing). It also does so after Add Kaspa, and at the Add Kaspa tap itself.
  - #8: pull to refresh reads what each Left to You vault holds right after finding it.
- **Android**:
  - #1 (High): `leastFee` prices the change the way the send builds it, on a fresh quantum address when a regular source is emptied. New `VaultTest` case.
  - #2: Back and a Cancel leave the Failed screen; this is the shared send screen, so every send gets it.
  - The Receive-sheet fix, the same as iPhone's.
  - Timed and Inheritance Vaults look on chain when opened.
  - Payer lists run Discover first.
  - Tests: 2,919 pass.
- **Desktop**:
  - #3: Send starts clean after Add Kaspa.
  - #5: the "didn't go out" note waits until sending ends.
  - #6: the buttons' layout is fixed.
  - #7a: the countdown ticks every second.
  - #7b: no double count while a hold is made.
  - #11: a look-ahead finds addresses made elsewhere before payer and own-address lists.
  - #12: Timed Vaults looks on chain when opened.
  - #13: the open Inheritance screen re-reads from the node; the post-check-in guard ends once the new day is seen.
  - The Receive-sheet fix.
  - Tests: 322 of 323 pass. The one that fails, a chess test, fails without the changes too.
  - #4 (backup fee) is not a bug: Desktop uses the same formula as iPhone, and the price follows the node's fee buckets at that moment.

Retest with all three on the same account (Desktop's test account, imported on Android too):
- Android found the Timed Vault and the Inheritance Vault by itself when their screens opened, with the same deposit address as the other two.
- Timed Vault:
  - Android put 1 TKAS on hold. The iPhone's open Receive sheet moved to the vault's new address by itself (checked on chain), and Desktop showed the hold with "This wasn't started on this device".
  - Desktop put it back, and Android and the iPhone both show 4.986132 TKAS with no hold.
- Inheritance Vault:
  - **Android made one paid by a regular address** (the High case): the payment plus 15 of 15 backup coins.
  - Android added 1 TKAS. Desktop listed the new vault on opening and Checked In (2:28 -> 2:30 PM).
  - Android's open Receive sheet moved to the 2:30 address by itself, and the iPhone shows the vault with the 2:30 end.
- Android refused the iPhone's other account as Trusted Address because it's already this account's Reset Address, with a clear message (correct).

## Not tested
- Move from Safe Address, Take Out, Sweep, Vault Addresses, Delete for Good.
- Mainnet (vaults are testnet only).

Test phrases for these testnet-only vaults are in the session scratchpad, not here.
