# Apple Pay in Buy with Debit Card inside K: a note for Trestly

**From:** K (the Kaspa chat, payments and wallet app)
**To:** Trestly (`trestly.io/buy`, the card on-ramp)
**Date:** 2026-12-02 (replaces the 2026-12-01 request, which is no longer needed)

## The short version

K now shows Apple Pay for card buys by itself. Nothing is needed from you except that the
`purchase` answer keeps carrying `stripePage`.

## Why K had no Apple Pay

K shows `https://trestly.io/buy` in a `WKWebView` with two user scripts (the `window.kusdt`
provider and the EIP-6963 "K" Ethereum provider that signs the USDC permit). WebKit disables
Apple Pay in any web view where the app has injected scripts, so Stripe's onramp window on the
page leaves Apple Pay out inside K.

## What K does

1. Your page signs the permit, then `POST /buy-api/purchase` answers with `session`,
   `clientSecret` and `stripePage` (the session's hosted Stripe onramp page).
2. K's script reads that answer (it doesn't change it) and K opens `stripePage` in
   `SFSafariViewController`, which runs no app scripts, so Apple Pay works there. K takes only
   https Stripe hosts (`link.com`, `stripe.com` and their subdomains).
3. Your page stays under it, mounts Stripe's window as usual and polls
   `/buy-api/order?session=`. Once paid it moves on, marks `kusdt.web.buy.paid:<session>`, and K
   closes the Safari view and follows the order as before.
4. If the person closes the Safari view without paying, K offers to open it again, and your
   page's own Stripe window still takes a card.

## What we'd ask

- Keep `stripePage` (and `session`) in the `purchase` answer, under those names. If either
  changes, K falls back to your page's own Stripe window (card only, no Apple Pay).
- If `stripePage` might ever point at a host other than `crypto.link.com` or a `stripe.com`
  host, tell us so K can allow it.

Google Pay isn't offered in any iOS app's web view (Stripe offers it on iPhone only in Chrome).
