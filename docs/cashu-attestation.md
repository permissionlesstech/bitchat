# Paying a receiver who is offline (NUT-XX)

A nearby payment (`cashu-nearby.md`) needs the receiver's mint: the receiver
swaps the token before it answers. This document covers the case where the
receiver has no internet. It implements the Cashu draft "NUT-XX: Attested
offline payments" on both clients. The NUT defines the payment request option,
the digest, the encrypted payload, the evidence formats and what a receiver may
count. Here is only what bitchat adds: how it travels on the nearby wire, the
policy values and the wallet behaviour. Both clients behave the same.

Paying a receiver who is offline is opt-in for the payer (see "Recovery phrase
and offline sending"). Receiving that way needs no setting.

Device evidence shows an approved app on an approved device. It does not prove
that coins were deleted and it does not survive a runtime compromise. Ecash is
final only once the mint has swapped it.

## How a payment is secured

The receiver states what it needs and the payer picks the strongest way that
applies:

| Receiver | Payer sends | Receiver counts it |
| -------- | ----------- | ------------------ |
| reaches a mint: request without `att` | a plain token, no evidence | after the swap: `accepted` |
| offline: request with `att` | ecash with evidence in a format the receiver listed, at most `mx` | at once: `pending` |
| offline, no usable evidence | nothing; the payment is refused before any debit | |

The NUT's locking option (payer online, receiver offline) is not implemented.

## On the wire

Nothing new is sent to a peer that did not ask for it. The additions use
member types and values from `e0` up, like the direct `SELECT`.

1. The request (broadcast, or `OFFER`) carries the NUT's option as one more
   member of the request map: `"att": { "k": <66 hex>, "f": [formats],
   "mx": sats }`. Readers that do not know it ignore it; the Cashu wallet
   app's request decoder does.
2. A payer that sends evidence puts the NUT's encrypted payload into `TOKEN`
   in place of the token string: `01` request id, `e1` the payer's fresh key
   `E` (33 bytes), `e2` the payload `c` (two-byte length). `c` is the NUT-18
   payload `{ id, mint, unit, proofs, att }` encrypted with standard NIP-44
   version 2 to `k`. `02` and `e1`/`e2` never travel together. This form is
   sent only in answer to a request with `att`.
3. The receipt to such a `TOKEN` may carry two more states in `02`: `e1`
   pending and `e2` unconfirmed, each with the amount in `03`. They are sent
   only to a payer that sent evidence.

There is no extra capability bit: `att` in a request says the receiver reads
the evidence form, and the evidence form says the payer reads the two states.

### The receiver's request

- `k` is a fresh secp256k1 key per request id. For a request made for a
  direct `SELECT` it is bound to the Noise key that asked. It is used once and
  dropped when the request closes (a direct one after 120 seconds, monotonic
  clock; at most 64 are open).
- The receiver reaches a mint when the mint itself answered a request within
  2 seconds; keys served from the wallet's cache do not count. The answer is
  reused for 10 seconds so a peer cannot make a device poll the mint. While
  any of its mints answers, the request lists those mints and has no `att`.
  Only when none answers does it carry `att`.
- `exp` is not sent: both sides time the exchange themselves. A payer honours
  it if a request carries one.
- `mx` is what the receiver still takes on evidence alone: 5 000 sat minus
  the evidence-backed ecash it has not settled yet, at most 1 023 per
  payment.
- `f` lists what can be verified now: `android-rkp` only while the revocation
  list is fresh, then `apple-appattest`.
- `m` then lists the wallet's mints whose keys the receiver has cached, at
  most 8; the payer pays from the first one it also uses and holds the exact
  amount at.
- A receiver that has no mint keys cached, can verify no format or has used
  up `mx` does not ask: its Nearby screen says the mint does not answer, and a
  direct `SELECT` is answered `rejected`, request not open. The payer has not
  debited anything yet.

Only a payment the user started (from the nearby list or with `/pay`) can
answer a request; a request never causes an unsolicited debit.

### Digest

As the NUT defines it. Concatenation is byte concatenation, text is UTF-8:

```
D = SHA256("cashu-att-pay-v1" || k || SHA256(secret_1) || … || SHA256(secret_n))
A = SHA256("cashu-att-enroll-v1")
```

`k` is the 33-byte compressed key; the secrets are taken in payload order.
Android generates a fresh P-256 key with attestation challenge `D`; its
certificate chain is the evidence and the key signs nothing. Apple enrolls
its App Attest key with client data hash `A` and asserts `D`; that signature
covers `SHA256(authenticatorData || D)`.

## Sending deletes

The order is: select proofs, make evidence, encrypt, delete, send. The proofs
are removed from the wallet before the message leaves and nothing readable is
written down. The message is repeated from memory every 3.5 seconds until the
receipt arrives, for 15 seconds at most. There is no outbox and no refund: a
payment lost in transit is lost, and a rejected one cannot be taken back. Anything that fails before the delete (no exact change, no evidence,
a refused request) leaves the balance untouched.

Both wallets keep their proofs in complete 1…512 sat denomination sets as far
as the balance allows, so any amount up to 1 023 sat is exact without the
mint. When the exact amount is not at hand and the mint is in reach, the
payer first swaps its proofs at the mint for change (the mint's fee applies).

The Android payer checks its own evidence with the receiver's verifier before
it deletes, and stops the payment if it fails. It uses its revocation list
whatever its age, or none: the receiver's list decides.

A plain token (wallet, a payment to a receiver that reaches its mint, or
`/pay` to a peer without nearby payments) is made by
the wallet library, which takes its proofs out of the spendable balance, so
they can never also be paid with evidence.

## Recovery phrase and offline sending

The NUT asks that a payer cannot recreate the proofs it deletes: their secrets
must not come from anything the user can export or restore. A wallet with a
recovery phrase is the opposite, so the wallet has two modes and the user
chooses.

- **Default: recovery phrase.** The ecash is derived from 12 words the wallet
  shows on request. Entering them in a wallet restores the ecash the listed
  mints still know (NUT-09/NUT-13); a different phrase is accepted only by a
  wallet that holds nothing. In this mode the wallet pays with plain tokens.
  When a receiver's request carries `att`, the payer refuses before anything
  is debited and tells the user to turn on offline sending.
- **Offline sending (opt-in).** The ecash is derived from a second seed that
  is made on the device, is never shown or exported and is not in any backup.
  The opt-in screen says what that costs: the phrase no longer restores the
  ecash, and losing the phone or deleting the app loses the money. The phrase
  is not shown in this mode.

Receiving does not depend on the mode: every wallet verifies evidence and
keeps offline payments.

Each mint has one database per seed (`wallet-<mint>.sqlite` under the phrase,
`offline-<mint>.sqlite` under the device seed). Payments are made from the
active one only. Switching the mode moves the ecash: the wallet under the new
seed swaps the other database's proofs at the mint, exactly as it swaps
received ecash, and only then are they removed from the old database. The
swap costs the mint's fee. Rules that keep this safe:

- Nothing is copied, exported or deleted before the mint has swapped. Until
  then the ecash is in the old database, afterwards in the new one.
- The switch needs every mint that holds ecash. Before the mode changes, the
  database that takes over is checked against its mint, so proofs that an
  interrupted move already spent are never offered in a payment.
- A move that was cut short is completed on the next sync: proofs the mint
  reports spent are dropped from the old database after the new wallet has
  fetched that swap's outputs from the mint (they derive from its seed), and
  the rest is swapped. iOS also runs the wallet library's saga recovery first.
- Ecash that could not move yet is shown as "on the move" and is not spent.
- Database files are never deleted, so the counters of both seeds survive.

The seeds are stored apart from everything a panic wipe removes: on iOS in a
keychain service of their own (this device only, not synchronised), on Android
in the wallet directory, sealed with an AndroidKeyStore key. A seed that
cannot be read stops the wallet instead of being replaced.

## Panic wipe

A panic wipe keeps the money and removes the traces of its use.

Kept: both seeds, unspent proofs, ecash received offline that still waits for
its swap, top-up invoices that may still be paid, a Lightning payment that is
under way, the mode, and mints that hold any of these. A token the wallet made
and nobody has claimed is still its ecash, so that history line stays.

Removed: the history, the names of the people who paid, payments the mint
refused, the wallet library's transaction log, finished or expired quotes,
spent proofs, and mints that hold nothing. The device's attestation key
record is removed with the rest of the app's keys on both clients; a new one
is made when the wallet next prepares to pay.

The wallet writes a marker before it starts, so a scrub that was cut short
runs again before the wallet is next used. Rows are deleted through the wallet
library: their bytes can remain in the database files' free pages until SQLite
reuses them. On iOS the superseded pocket wallet is erased; the sat ecash it
could still spend is first written out as tokens, which the wallet claims
when their mint answers.

## Receiving

A plain token is handled as `cashu-nearby.md` says: the receiver swaps it, and
without the mint it answers `rejected`, not claimed, so the payer takes it
back. That is also what a payer gets that ignores `att`, such as the Cashu
wallet app.

A `TOKEN` with evidence is refused only if it is not valid money: a mint the
request did not name, a proof the mint did not sign (NUT-12 DLEQ against
cached keys), a secret that occurs twice or was received before, or a payload
that cannot be read. It is answered `rejected`: reason 03 when the payload
cannot be opened or the request never carried `att`, 04 when the wallet
refuses the ecash. The amount is not compared with the request: the payer has
already deleted what it sent.

Everything valid is kept at once. If the mint answers after all, the receiver
then swaps it and answers `accepted`, or `rejected`, not claimed, when the
mint refuses it. Otherwise it is swapped later and until then is in one of
two states, which the receipt carries:

- `pending` – accepted evidence, within the limit, signature checked. It is
  shown as received.
- `unconfirmed` – refused evidence, over the limit, or a keyset whose keys are
  not cached. It is shown as not counted.

Both settle at launch, when the wallet is opened, on `/wallet` and after a
payment arrives: for every mint that answers within 6 seconds the wallet
fetches new keysets, re-checks every signature, asks the mint which proofs
are spent and swaps the rest in one batch. Ecash the mint did not sign or has
already redeemed is marked failed and shown to the user.

Proofs on v3 keysets are not accepted yet: neither wallet library reads them,
so NUT-00 receive-time verification does not apply.

## Android acceptance policy (`android-rkp`)

- Full X.509 path validation to Google's remote-provisioning root, pinned by
  the SHA-256 of its public key. The older factory root is not trusted.
  Network fetching is disabled during verification.
- The certificate that issued the payment key's certificate must carry the
  provisioning-info extension (`1.3.6.1.4.1.11129.2.1.30`). Factory-provisioned
  attestation keys are shared between devices and are refused.
- Only the key description nearest the root is trusted and it must certify the
  payment key itself, with attestation challenge `D`. Appended child
  certificates are refused.
- Both security levels must be TrustedEnvironment (1) or StrongBox (2). The
  key's origin must be Generated (0).
- Locked bootloader; Verified (0), or SelfSigned (1) with an allowed official
  GrapheneOS boot key. Remote provisioning does not imply a stock OS, so this
  check stays. Other custom ROMs are refused.
- Android 13 or newer. OS, vendor and boot patch levels must be present, no
  older than the first day of the month six months ago and no more than 31
  days in the future (UTC).
- Package `com.bitchat.droid`, build number at least 43, signed with the
  production release key. A separately signed Play build needs its signing
  certificate added to BOTH clients first.

GrapheneOS keys come from its official attestation compatibility guide.

## Apple acceptance policy (`apple-appattest`)

- Full X.509 path validation to the Apple App Attestation root.
- Credential public-key binding, the exact DER nonce extension over `A`, a
  known App ID, a zero enrollment counter and the production `appattest`
  AAGUID.
- Signed release metadata on enrollment and assertion, read from the map that
  follows the fixed part of the authenticator data: `apple_validation_category_01`
  (four little-endian bytes) must be TestFlight (2) or App Store (4), and
  `apple_bundle_version_01` a numeric build of at least 2. Development builds
  (3), other encodings and missing metadata fail closed.
- The assertion counter must be positive. It is not stored: a replayed
  assertion signs a digest whose request key is used up.
- Enrollment is at most seven days old, measured from the credential
  certificate's notBefore. `/wallet` renews it and needs Apple connectivity;
  assertions work offline afterwards.

App Attest says nothing about the state of the operating system. A jailbroken
device with a valid enrollment can still produce accepted evidence.

## Development policy

Debug builds can switch on a relaxed policy for test devices through the debug
hooks (`dev` step). It accepts any Android app signer and build number (a
build from a branch carries the number of the release before it) and, for
Apple, the development AAGUID, any App ID and missing release metadata.
Everything else is still checked. Release builds cannot switch it on.

## Security data and offline window

`/wallet` refreshes Google's revocation list from
`https://android.googleapis.com/attestation/status` and stores the validated
snapshot with its fetch time. A listed serial, a missing snapshot, one older
than seven days or one more than five minutes in the future refuses Android
evidence; the receiver then stops listing `android-rkp`. A failed fetch never
clears or extends a snapshot, and nothing is fetched during a payment.

Roots, OS keys and release keys ship with app updates and must change in both
clients. Remotely provisioned attestation certificates are short-lived. A
device that stays offline until they expire can no longer make evidence and
can then pay only receivers that are online. Local clocks are trusted for all
age checks.

## Upgrading from earlier test builds

No earlier build was released. A test phone that had offline sending on keeps
that ecash: the device seed, its databases (`offline-<mint>.sqlite`) and the
ecash that waits to settle keep their names and places and are opened again.
The JSON messages of those builds (Noise payload `0x38`) are gone.

## The Cashu wallet app

The Cashu wallet app (cashubtc/wallet) does not implement the NUT. Its payer
ignores `att` and sends a plain token, which an offline bitchat receiver
answers with `rejected`, not claimed; the wallet takes it back. Its receiver
never asks with `att`. Both directions work as soon as that app implements the
NUT, without another change to the wire.

## Validation

Both suites read the byte-identical synthetic fixture
`cashu-attestation-v3.json`, generated by
`tools/testing/generate_cashu_attestation_vectors.py` in the Android
repository. It holds the NUT's digest vectors, a NIP-44 envelope around a
whole payment, and evidence cases: stock Android and GrapheneOS, Apple
production and TestFlight in the layout iOS emits, forged child certificates, factory-provisioned and
foreign roots, software and imported keys, old apps and patches, wrong
signers, expiry, development keys with and without the development policy,
missing release metadata, bad counters and evidence made for other proofs.
The Swift suite also runs a temporary wallet through delete-on-send, a failed
seal, ecash received twice, the mint list, a token from an unknown mint, the
recovery phrase with an interrupted move, and a panic wipe. The Android suite
checks that the sandbox wipe keeps the wallet directory and its mint list.
Tests use no production keys, funds or device data.

The debug hooks drive a real device: `selftest` makes and verifies evidence,
`offline` / `offline=off` plays an unreachable mint, `exact=<sats>` picks the
proofs a payment would send (asking the mint for change if needed) and keeps
them, `optin=on|off` switches offline sending, `dev` / `dev=off` switches the
development policy, `phrase` logs a fingerprint of the seeds (never the
words), and the nearby steps of `cashu-nearby.md` pay for real.

References:
- https://developer.android.com/privacy-and-security/security-key-attestation
- https://source.android.com/docs/security/features/keystore/attestation
- https://grapheneos.org/articles/attestation-compatibility-guide
- https://developer.apple.com/documentation/devicecheck/validating-apps-that-connect-to-your-server
- https://github.com/nostr-protocol/nips/blob/master/44.md
