# Cashu wallet and nearby payments

bitchat has a Cashu wallet and pays people nearby over the mesh. The payment
protocol is the one the Cashu wallet app (cashubtc/wallet, "Nearby") speaks, so
the two apps pay each other. That protocol has no written specification; this
document records it as bitchat implements it, with what bitchat adds: a
`SELECT` without a broadcast, and payments to a receiver who has no internet
(`cashu-attestation.md`). Both clients behave the same.

## The wallet

One wallet built on CDK holds a list of mints, each with its own balance; the
first is the default for top-ups. The list starts empty: no mint is
preselected, and the user adds one by its address or by claiming a token from
it. It has its own place in the app (a root tab
on iOS, a screen behind the header icon on Android) to receive (Lightning
invoice, pasted token or a nearby payment), send (token, Lightning invoice or
a nearby payment), add or remove mints and read the history. `/wallet` shows
the same state in chat and `/pay <sats>` pays the person in a private chat.

The ecash is derived from a 12-word recovery phrase the wallet shows on
request. Entering the words in a wallet restores the ecash the listed mints
still know (NUT-09/NUT-13); a different phrase is accepted only by a wallet
that holds nothing. The phrase is stored apart from everything a panic wipe
removes (iOS: a keychain service of its own, this device only; Android: the
wallet directory, sealed with an AndroidKeyStore key). A phrase that cannot be
read stops the wallet instead of being replaced.

The wallet contacts nobody until it has been used once. Only sat ecash is
handled.

Mint traffic follows bitchat's Tor setting. With Tor on, every request to a
mint leaves through Tor, and while Tor is not up it fails instead of going out
directly; with Tor off the wallet connects directly. The wallet library (cdk)
opens its own connections and takes its proxy from the process environment, so
the wallet sets that variable before it uses the library: on Android to Tor's
SOCKS port (`ALL_PROXY`), on iOS to a loopback HTTP CONNECT bridge
(`CashuTor.swift`, `https_proxy`) that hands each connection to Tor's SOCKS
port and passes on only requests that carry its secret. The mint's name is
resolved by Tor, and TLS stays end to end. The library's own proxy option is
not used: in cdk 0.16 it skips the TLS certificate check, in cdk 0.18 it
rejects every address with a port. On iOS bitchat keeps Tor off until it has
location access, a favourite or a channel; the wallet then starts Tor alone,
with the relays still disconnected. A mint counts as out of reach after 8
seconds through Tor instead of 2.

One connection is not covered: while a Lightning payment stays pending at the
mint, the library waits for it on a WebSocket that it opens to that mint
directly.

Paying a receiver who has no internet is opt-in: it moves the ecash under a
second seed that never leaves the device, so the phrase no longer restores it
(`cashu-attestation.md`, "Recovery phrase and offline sending").

A panic wipe keeps the ecash and removes the history: kept are the seeds,
unspent proofs, ecash received offline that still waits for its swap, top-up invoices that may still be paid, a Lightning payment
under way, a token nobody has claimed yet, and the mints that hold any of
these. The wallet writes a marker first, so a wipe that was cut short runs
again before the wallet is next used. On iOS the pocket wallet of earlier
versions (`CashuWalletStore`) is superseded: its sat balance moves into this
wallet at launch and on every sync, mint by mint, when that mint answers.

## A nearby payment

The receiver asks, the payer picks the receiver and sends a token, the
receiver swaps it at the mint and answers.

```
receiver                                   payer
  REQUEST broadcast (signed) ───────────▶  lists it
                             ◀───────────  Noise XX handshake (list: a new one)
                             ◀───────────  SELECT
  OFFER ────────────────────────────────▶  checks it against the session
                             ◀───────────  VERIFY started, every 2 s   ┐ emoji check,
                             ◀───────────  VERIFY matched              ┘ list payments only
                             ◀───────────  TOKEN, again every 3.5 s
  swap at the mint
  RECEIPT (three times) ────────────────▶  done
  CANCEL broadcast
```

Two ways lead into it:

- **The nearby list.** The receiver opens Receive › Nearby; the payer opens
  Send › Nearby, picks the receiver from the list and compares four emojis
  with them before paying.
- **`/pay <sats>` in a private chat.** The payer already chose the person, so
  there is no broadcast and no emoji check: `SELECT` carries the `direct`
  member and the receiver answers with a request made for that payment. It is
  sent only to peers that advertise capability bit 23, because the wallet
  app's decoders refuse members they do not know. A peer without the bit gets
  a bearer token as a chat message instead.

The receiver is visible only while its Nearby screen is open. Its request
lists the mints that answered a request within 2 seconds (the answer is reused
for 10 seconds). When none answers it cannot swap; it then asks with `att`
for a payment it can count without the mint, if it is able to verify one, and
otherwise does not ask (`cashu-attestation.md`).

### Outcomes

| Receiver's mint | Receipt | Payer |
|---|---|---|
| swaps the token | accepted, with the amount that arrived | paid |
| refuses it, or does not answer | rejected, not claimed | takes the token back |
| not asked: wrong mint or unit, too little, unreadable token, closed request, busy | rejected, with the reason | takes the token back |
| no receipt within 15 s | | sent, not confirmed; the token stays in its history and can be taken back |

Taking a token back is a swap at the payer's mint and costs that mint's fee.
If the mint does not answer, the wallet tries again on its next sync. A
receiver that answered "not claimed" may still hold the token, so the payer
swaps as soon as it can. A rejection that arrives after the 15 seconds still
brings the token back.

The amount on a receipt is what arrived after the receiver's mint took its
fee. The payer records what left its wallet.

A request with `att` comes from a receiver without internet:

| Payer | Sends | Receipt | Payer |
|---|---|---|---|
| offline sending on | ecash with device evidence, at most `mx` | pending: counted, swapped later | paid, settles when the receiver is online |
| | | unconfirmed: kept, not counted until swapped | sent, not counted yet |
| | | rejected: not valid money | lost: evidence payments are not taken back |
| | | accepted: the mint answered after all | paid |
| offline sending off | nothing, refused before any debit | | told to turn on offline sending |
| does not know `att` (the Cashu wallet app, older bitchat) | a plain token | rejected, not claimed | takes the token back |

## Mesh packets

Two broadcast packet types, both signed with the sender's Ed25519 announce key
like a public message, recipient `ff…ff`, TTL 7:

| Type | Name | Body |
|---|---|---|
| `0x30` | payment request | `01` request id, `02` request, `03` expiry (optional, 8-byte Unix seconds) |
| `0x31` | cancel | `01` request id |

A client accepts them only from a peer whose announcement it has verified,
with a valid signature and a timestamp within the mesh's replay window, drops
duplicates and relays them like other broadcasts. The request is re-broadcast
every 3.5 seconds while the receiver is visible, and a list entry is dropped
25 seconds after its last broadcast, on `cancel`, or when its peer leaves.
A payer that hears `cancel` for the request it is paying, before its token
has left, stops there and makes no token.

Five Noise payload types, inside `noiseEncrypted`:

| Type | Name | Direction | Body |
|---|---|---|---|
| `0x33` | `SELECT` | payer → receiver | `01` request id, `02` commitment (optional, 32 bytes), `e0` direct (optional, one byte `01`) |
| `0x30` | `OFFER` | receiver → payer | `01` request id, `02` request, `03` receiver nonce (optional, 32 bytes) |
| `0x34` | `VERIFY` | both | `01` request id, `02` status: `01` started, `02` matched, `03` stopped, `03` payer nonce (32 bytes, only with started) |
| `0x31` | `TOKEN` | payer → receiver | `01` request id, then `02` token, or `e1` key (33 bytes) and `e2` encrypted payload |
| `0x32` | `RECEIPT` | receiver → payer | `01` request id, `02` status: `01` accepted, `02` rejected, `e1` pending, `e2` unconfirmed, `03` amount (8 bytes, above 0), `05` reason |

Every member is type, length, value. The length is one byte, except for `02`
in the request broadcast, `OFFER` and `TOKEN` and for `e2`, where it is two bytes
big-endian. Text is UTF-8; a request id is 1 to 255 bytes. A body with a
member the decoder does not know, a wrong length or a missing required member
is dropped as a whole, and so is one that repeats a commitment or nonce.
`04` in a receipt carried text in early wallet builds
and is refused.

Receipt reasons: `00` unspecified, `01` request not open, `02` receiver busy,
`03` not a readable token, `04` wrong mint, wrong unit or too little, `05`
the mint did not redeem it. A reason this version does not know reads as `00`.
Only codes travel; each device words them itself.

`e0`, `e1` and `e2` are bitchat's additions. Additions use member types and
status values from `e0` up so they cannot collide with the wallet app's, and
are sent only to a peer that showed it reads them: `e0` to a peer with
capability bit 23, the `TOKEN` with `e1` and `e2` in answer to a request with
`att`, the two receipt states to a payer that sent that `TOKEN`.

### The request

A NUT-18 payment request, `creqA` followed by unpadded base64url CBOR:

```
{ "i": id, "a": amount?, "u": "sat", "s": true?, "m": [mints]?, "d": text?,
  "t": [ { "t": "bitchat", "a": <Noise static key, 64 hex>, "g": [["s", <Ed25519 key, 64 hex>]] } ],
  "att": { "k": <secp256k1 key, 66 hex>, "f": [formats], "mx": sats? }? }
```

Members a reader does not know are ignored, also inside `att`. `att` is
NUT-XX's option and is present only when the receiver has no internet; a
request whose `att` has no usable key or no format is not paid. bitchat lists the mints of its
wallet that answer at that moment (at most 8) and accepts ecash only from
those; a request without `m`
(the wallet app's default) takes any mint. A payer pays from a mint the
request lists, the one where it holds the most. The token's value is the
amount; the receiver's fee comes out of it. An amount that fee would take
whole is refused before a token is made: it could be neither claimed nor
taken back.

A payer accepts a request only if

- its id is the one in the broadcast or `SELECT`,
- its Noise key is the key of the peer that announced it and, for an `OFFER`,
  the static key of the Noise session it arrived on,
- its Ed25519 key, when present, is that peer's announce key.

### The emoji check

Each side adds a fresh 32-byte nonce, and the payer commits to its own before
it sees the receiver's, so neither can choose a nonce that steers the result:

```
commit = SHA-256("cashu-nearby-sas-commit-v2" || h || payerNonce || id)
digest = SHA-256("cashu-nearby-sas-v2" || h || payerNonce || receiverNonce || id)
```

`h` is the final handshake hash of the Noise session and `id` the request id
as UTF-8. `SELECT` carries `commit`, the `OFFER` that answers it carries
`receiverNonce`, and `started` reveals `payerNonce`. The code is the entries
`digest[0]` … `digest[3]` of a fixed list of 256 emojis, shown in that order
with their names. A device in the middle runs two handshakes and shows two
different codes.

A session takes one commitment. The payer starts a list payment with a new
handshake and makes a new nonce for every handshake after it. The receiver
answers a repeated `SELECT` with the same nonce and does not answer one whose
commitment changed. It shows emojis only for a `started` whose nonce fits the
commitment made on that session; the payer shows them only after an `OFFER`
with a nonce.

The payer sends `started` when it shows the emojis and every 2 seconds while
it waits, `matched` when the user confirms, `stopped` when the user says they
differ or leaves. The receiver shows the same emojis from `started` on, may
answer `stopped`, and treats a `TOKEN` as `matched`. It gives up 10 seconds
after the last `started`, and 60 seconds after a `SELECT` or `matched` that
no token follows (a token that still comes is taken). After `stopped` both sides drop that Noise session,
so the next attempt shows new emojis: the side that said it after its three
sends, the side that heard it about a second later, once those repeats have
passed (bitchat answers a message it cannot decrypt with a new handshake). Only the payer confirms.

A payer that has heard nothing from the receiver for 10 seconds when it is
about to make the token repeats its `SELECT` first and waits for the `OFFER`,
over a new handshake if the old session gives no answer. Without an answer
nothing is sent.

The wallet app starts a new handshake for every payment and, as a payer,
answers none. bitchat revalidates a session it kept when the peer returns on
a new link, and while that handshake runs the side with the lower peer ID
ignores the other's. So bitchat drops its session with a peer that does not
announce nearby payments (the wallet app) about a second after a receipt went
out or arrived. A payment left unconfirmed keeps its session for a late
receipt.

Every payment from the nearby list is checked; receivers are not remembered.

### Receiving a token

One token is settled at a time. A second one gets `receiver busy`; the same
token again while its swap runs gets no answer, and afterwards the same
receipt. The token must be readable, from a mint the request listed, in sat
and at least the amount asked for. After an accepted payment the request is
closed and cancelled.

A request made for a direct `SELECT` is bound to the Noise key that asked,
used once and dropped after 120 seconds; at most 64 are open.

A `TOKEN` with `e1` and `e2` is read only for a request that carried `att`,
with that request's key; `cashu-attestation.md` says how it is checked and
kept. After a pending or unconfirmed payment the request closes like after an
accepted one.

## Validation

Both suites read the byte-identical synthetic fixture `cashu-nearby-v1.json`,
written by `tools/testing/generate_cashu_nearby_vectors.py` in the Android
repository. It holds the emoji list with the wallet app's published
vector, requests as the wallet app encodes them, every message with its
bytes, and malformed input that must be refused. The evidence itself has its
own fixture (`cashu-attestation.md`). Tests use no real keys or funds.

Debug builds take a script (iOS: launch argument `-cashuDebug "…"`, Android:
a broadcast to `CashuDebugReceiver`) that drives a real device: `fund`,
`token`, `claim`, `wallet`, `history`, `pay=<sats>` (as `/pay` to a capable
peer), `nearby=<sats|0|off>` (ask as Receive › Nearby does),
`nearbylist=<n>`, `nearbypay=<sats>[,<name>]` (pay from the list),
`nearbycheck=match|stop` (what the script answers at the emoji check),
`offline` / `offline=off` (play an unreachable mint) and `optin=on|off`
(offline sending).
