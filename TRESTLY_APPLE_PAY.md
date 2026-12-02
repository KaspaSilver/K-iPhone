# Apple Pay in Buy with Debit Card inside K: a request from K

**From:** K (the Kaspa chat, payments and wallet app)
**To:** Trestly (`trestly.io/buy`, the card on-ramp)
**Date:** 2026-12-01

## The short version

Trestly's buy page now offers Apple Pay and Google Pay. Inside K, the Apple Pay button almost
certainly won't appear.

- **Why:** K opens the buy page in its own web view and adds two scripts to it, which the flow
  needs. Apple turns Apple Pay off inside any app web view that has added scripts.
- **Google Pay:** Stripe offers it on iPhone only in Chrome, so it isn't available in any iOS
  app's web view, K's included.
- **What we'd like:** the payment step on a page K can open **without** its scripts, in Apple's
  Safari view. Apple Pay then works there, and the person comes back to the page with K's scripts
  for the rest. The details are below.

## How K runs the buy page today

K shows `https://trestly.io/buy` in a `WKWebView`. Two user scripts are added at document start,
main frame only, in the page's world:

1. **`window.kusdt`**: the kUSDT wallet provider (kusdt-open SPEC §14).
   - Script message handler `kapay`.
   - Announced with `kusdt:announceProvider` and `kusdt#initialized`, rdns `com.kachat.wallet`.
   - "Use K" fills the Kaspa address from it.
2. **An EIP-6963 Ethereum provider named "K"**.
   - Script message handler `kachatEthereum`, rdns `com.kachat.wallet`.
   - It answers `eth_accounts`, `eth_chainId` (mainnet) and `eth_signTypedData_v4`, the latter
     only for your USDC permit on Ethereum mainnet.
   - That permit is what lets your bridge deposit the USDC as kUSDT.
   - The same script reads your `kusdt.web.buy.last` and `kusdt.web.buy.paid:<session>`
     `localStorage` keys and the `?session=` address, so K can follow the order.

K also follows a paid order on its own through `GET /buy-api/order?session=<id>` (and the API's
`/deposits/1/<nonce>`), and reopens an unfinished order at `https://trestly.io/buy?session=<id>`.

## Why Apple Pay can't show there

WebKit disables Apple Pay (Apple Pay JS and the Payment Request API) in a `WKWebView` once the app
has injected user scripts or evaluated JavaScript in it, to keep app code away from the payment.

- `ApplePaySession.canMakePayments()` reads false there, so Stripe's Express Checkout / Payment
  Request button leaves Apple Pay out.
- K can't drop the scripts for the whole page: the address fill comes before payment, and the
  permit signature comes after it.

**Check:** open the buy page in Safari on an iPhone with a card in Wallet, then in K (Wallet >
Buy > Buy Kaspa with Debit Card). If Safari shows Apple Pay and K doesn't, this is the cause.

## What we'd like (preferred)

Put the card payment step on its own page that K can open in `SFSafariViewController`, Apple's
Safari view. It runs no app scripts, so Apple Pay works there.

1. When the buy page is ready to take payment and it is running inside K, it hands K the payment
   URL instead of showing Stripe's form.
   - **How it knows it's inside K:** `window.kusdt` / the "K" provider with rdns
     `com.kachat.wallet`.
   - **How it hands the URL over** (either works for us):
     - `window.webkit.messageHandlers.kachatEthereum.postMessage({ method: "k_openCheckout", params: [url] })`;
     - or navigate the top frame to an `https://` URL we agree on, which K catches and opens in
       the Safari view instead.
2. The payment URL is a page of yours with no K scripts: your own checkout page, or Stripe Checkout
   (`checkout.stripe.com`). It shows Stripe's form with Apple Pay and the card fields, tied to the
   same order `session`.
3. After payment, that page shows "Paid, return to K" (a success URL of your choice). The person
   closes the Safari view.
4. K is already polling `GET /buy-api/order?session=<id>`. Once the order reads paid, K reloads
   `https://trestly.io/buy?session=<id>` in its own web view, with both providers, and the permit
   step carries on as today.

No universal link or custom URL scheme is needed: the order's session ties the two halves
together, and K already follows it.

### What we need from you

- The hand-off (1), using whichever of the two ways suits you.
- A payment page that runs without K's scripts (2).
- The order reading "paid" from `/buy-api/order?session=` soon after Stripe confirms. It already
  does.
- `trestly.io/buy?session=<id>` going straight to the permit step for a paid order. It already
  reopens an order, so this may already be true.

## Alternative

Trestly could ship the payment step natively, through Stripe's iOS SDK in an app. That isn't
possible for a web on-ramp that K embeds, so the Safari-view hand-off above is the practical
route.

## What K will do on its side

- Handle `k_openCheckout` (or the agreed URL), allowing only your `https` checkout host(s), and
  open it in `SFSafariViewController`.
- Keep following the order by session, and come back to the buy page for the permit once it's
  paid.
- Nothing changes for the permit: K still signs only the USDC permit it shows the person, on
  Approve.

## Questions for you

1. Which hand-off do you prefer: the message or a navigation K catches?
2. Is the payment page yours or Stripe Checkout? Which host(s) should K allow?
3. Does `trestly.io/buy?session=<id>` already resume a paid order at the permit step?
