# Invites: 0.2 KAS for someone new

Owner, 2026-12-04. Whoever owns a .kachat username makes invite links that a shared pot pays for. A new person opens one and has
0.2 KAS on their Chatting Address to start with. No server and no indexer has a part in it. Built in K for iOS; how it works on chain, for
other clients, is MESSAGING.md, "Invites".

## How it works

- **The pot** is one address (a contract). Anyone can send Kaspa to it; nobody can take it out, whoever made it included.
- **One invite a week per username, up to 5 saved** (owner: 3 at first).
- **Invite Someone** takes everything saved up out of the pot at once, into a small contract of the inviter's (the book), and puts one behind a link. The
  rest wait there for the next ones. The network remembers only when the username last moved, so taking 1 of 5 would lose the other 4.
- **The link** is a link or QR code as a Kaspa Gift's, and opens the same page. The first to open it gets ordinary Kaspa.
- **Not opened in 30 days**, it goes back to the pot, never to whoever made it. So do saved ones not used for half a year. Cancelling one sends it back too.
- The network fees come out of the pot and the invite: neither side needs any Kaspa.
- **Renewing, extending, listing or moving a username starts its count over.** Its page says so while it has invites ready, and Keep Them sets them aside first.
- K opens one invite per phone, nobody their own, and none for an account that holds a username (owner, 2026-12-04: whoever has one isn't new;
  `InviteManager.isNotNew`). When usernames can't be looked up within 8 seconds, it opens: that must never keep someone new out. All this stops people, not programs.

## In K

Chats > Invite, at the right of the title, for username owners only (owner, 2026-12-04): the pot and its Add are in there too. `InviteContracts` (what the contracts compile to: written by
`scripts/invite_check/compile.py`, never by hand), `Invites.swift` (its transactions, the link, the phone's mark), `InviteManager` (counts, making, opening, sending back), `InviteViews.swift`,
`KachatNames.Builder.invite`. Debug builds launched with `KACHAT_FAKE_INVITES=1` show three that aren't there and send nothing.

## The numbers

- 0.2 KAS lands. It sends about **105 short messages** (about 0.0018 KAS each), 100 of 100 characters, 87 of 300. The
  last 0.013 KAS can't be sent: a coin that small is too heavy for the network.
- An invite costs the pot about 0.21 KAS: 100 KAS is about 470 invites, and 100 usernames using every one of theirs take about
  1,100 KAS a year.
- **Someone inviting only themselves** gets at most about 11.6 KAS a year from a username that costs 35, then 8.75 a year: behind for about 9 years, then ahead by 3 a
  year. One a day would pay off within months: don't.

## Keep the pot small, and top it up

A pot's rules can never change, and two things are outside what they can hold (audit 2026-12-04):

- **For a miner, usernames are nearly free.** A username's price is the transaction's network fee, which goes to whoever mines the block. A miner who puts their own registrations in their own
  blocks gets the price back and can farm invites with as many names as they like. At today's price of Kaspa it isn't worth anyone's while (a thousand such names take about 240 KAS a week), but a
  big pot would invite it.
- **If Kaspa makes blocks faster**, the pot's weeks get shorter with it, since a script counts in blocks (at ten times the rate, a week is 17 hours). For a while after that usernames also look expired to it and nobody can
  invite, until five years of blocks have gone by (`FAR`); then it isn't asked any more and the pot opens again: about 6 months closed at twice the rate, 8 at three times, 3 at ten times. Before such a change, K should stop
  offering Add and let the pot run dry, and an update brings a new one.

At today's rate `FAR` comes in December 2031. From then on an expired username can make invites until someone reclaims it, which anyone may 90 days after it expired, and keeps about 1 KAS for.

A new username registry needs a new pot too. The old one keeps paying the old registry's names.

## How the network knows

The username's own coin is spent back to its owner in the same transaction. Its owner signs for that, and its age starts again, so
nothing else has to remember when they last made invites (`OpTxInputDaaScore`). What follows from it:
- a username just claimed, moved, listed, extended or renewed waits a week first;
- one that's for sale has to be taken off sale first.

**The limit is the username's, not its address's.** Several usernames on one address each have their own invites, and each has to be
paid for. Sending one to another address starts its weeks at zero, so passing it around only loses what was saved.

**One nobody renews stops** (found 2026-12-04, when the owner asked about moving them around): the username contract lets an expired
name move until someone reclaims it, so it could have made invites for years without the 8.75 KAS. A script can't ask whether a day has
passed, only how old a coin is, so the pot checks that the username was paid for when it last moved: an expired one makes one more
batch at most. `clockDaa` / `clockMs` are one moment in the network's two clocks, and the time after it is counted at ten blocks a second.

Three or more payments of 0.2 KAS in one transaction are over the network's storage limit, which is why there's a book.

## What has been tried

- `contracts/invite_test.rs`, in kachat-domains' harness (its first lines say how to run it): the real username contract, Kaspa's script engine and its transaction rules, on the very pots in the app. What must
  work does, and about 70 ways to cheat are refused, with 6,000 transactions changed at random.
- `scripts/invite_check`: every transaction K makes (`InviteSelfTest`), judged by the same rules, and refused once anything in it is changed. **Run both after any change.**
- **An independent audit** (2026-12-04) with 40,000 more at random found no way to take Kaspa out. It found that anyone could mark the pot's coins as some covenant's, for free, so that K (and other wallets) passed them over: every
  output to the pot must now be an ordinary coin. Putting coins together is now only for small ones, so nobody can make the whole pot one coin everyone waits for. A second pass on the fixed contracts found nothing more to fix in them: whoever puts small coins together can keep up to 0.004 KAS of each coin's fee
  allowance, which costs more to set up than it brings.

## Before it's on

Testnet first (a week is ten minutes there, 30 days an hour): add to the testnet pot, make invites with a test username, open one, let one go back. Then a small mainnet pot.

## Turned down

- **A check that a phone hasn't had one before** (Apple's and Google's): needs a server.
- **Starter Kaspa**, which could only ever pay for K messages, open to everyone: in effect a second chatting address.
- **Always, or one a day**: one person could take the pot, or profit within months.
