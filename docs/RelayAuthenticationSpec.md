# Relay Authentication (NIP-42) Spec

## Overview

Relays can require [NIP-42](https://github.com/nostr-protocol/nips/blob/master/42.md)
authentication before serving private `#p` inbox subscriptions (`kind 1059`
gift wraps addressed to a single recipient public key), rejecting the `REQ`
with `CLOSED` and an `auth-required:` prefix (including `strfry`'s
`ERROR: auth-required:` form). On iOS, NIP-42 authentication
is scoped strictly to `#p` inbox `REQ` subscriptions whose filter already
names that public key on the socket.

## Event kind

| Kind  | Name       | Direction     | Notes |
|-------|------------|---------------|-------|
| 22242 | relay auth | client→relay  | Sent only via the `AUTH` frame to the challenging relay; never published as an `EVENT`. |

```json
["AUTH", {"id": "<event id>", "pubkey": "<identity>",
          "created_at": 1700000000, "kind": 22242,
          "tags": [["relay", "wss://relay.example/"],
                   ["challenge", "<challenge>"]],
          "content": "", "sig": "<schnorr>"}]
```

The proof has empty content, the current Unix timestamp, and `relay` and
`challenge` tags bound to the connection the challenge came from.

## Client rules

- **Inbox `#p` `REQ`s only:** Only single-recipient `#p` inbox subscriptions
  with an explicit `authenticationIdentity` closure whose resolved public key
  matches the filter's `#p` recipient may authenticate:
  - Account DM / hybrid group inbox (`"chat-messages"` on `.nostrDM`) proves
    the persistent account identity while it remains current.
  - Location-channel DM mailboxes (`subscribeGeoDM` and
    `replaceNostrMessageHandlingSubscription` on `.nostrGeo(geohash)`) prove
    that channel's derived identity while the channel and identity remain
    active.
- **No `AUTH` on writes or passive reads:** Outgoing `kind 1059` gift wraps
  travel on dedicated send pools (`#3046`) and never send `AUTH` proofs so
  sender anonymity is preserved. Passive geohash reads, sampling, Place Feed,
  Home Feed follow reads, remote kind-0 profile lookups, kind-10050 relay
  list writes, gateway uplinks, mesh-bridge traffic, and courier drops never
  authenticate.
- **Challenge alone discloses nothing:** Each WebSocket (`RelayPoolKey`) owns
  a single `@MainActor` `NostrRelayAuthentication` struct bound to its exact
  `connectionID`. A relay `AUTH` frame is stored without sending a proof
  until a qualifying `#p` inbox subscription receives `CLOSED auth-required:`.
- **Strict `OK` and `CLOSED` handling:** Only an `OK` frame whose third
  element is a real JSON boolean `true` (`CFBooleanGetTypeID()`) and whose
  event ID matches the in-flight proof authorizes retries. `CLOSED` frames
  accept three or more elements (preserving optional NIP-01 trailing metadata
  such as retry-after milliseconds). Any `CLOSED` frame that does not schedule
  a retry (non-auth `CLOSED`, unauthenticated or non-`#p` `auth-required:`,
  denied proof, or exhausted retry budget) immediately clears
  `subscriptions[poolKey]` and drops the relay from `eoseTrackers` so callers
  do not stall until the EOSE fallback timeout; idle teardown after `CLOSED`
  keeps the relay in `subscriptionRequestState[id].relayURLs`
  (`pruneSubscriptionIntent: false`) so the next reconnect re-sends the `REQ`.
- **Bounded, fail-closed, per-key state:** Each socket allows at most 32
  identities, 3 proof attempts per identity (consumed only when a proof is
  actually sent), 500 blocked subscriptions, and challenges up to 4096
  characters. Authorization is tracked independently per public key on a
  socket. Disconnect, release (`dropRelayPools`), replacement, forged-signature
  quarantine, and panic wipe (`resetForPanicWipe`) discard authentication state
  immediately.
- **Replay revalidation:** Immediately before sending a proof or replaying
  a subscription after `OK`, active subscription state, generation, signer
  match, socket ownership, and network activation are re-checked atomically on
  the main actor. Idle teardown (`isRelayPoolIdle`) treats in-flight auth as
  active work so non-standing pools are not closed before `AUTH` completes.

## Testing

- `NostrRelayAuthenticationTests` (Swift Testing) — verifies the kind-22242
  NIP-01 golden vector (`7bd62f9e…`) and the single `@MainActor`
  `NostrRelayAuthentication` struct semantics (per-key isolation, deferred
  `attempted` marking until `recordProof`, challenge rotation, denial
  termination, bounds, and validator checks).
- `NostrRelayManagerTests` (`test_relayAuth_*`) — offline mock-relay tests
  covering account and channel `#p` inbox authentication, independent keys on
  one socket, non-`#p` and omitted-signer fail-closed behavior, `CLOSED`
  cleanup and immediate EOSE settlement (non-auth, unauthenticated
  `auth-required:`, and denied `AUTH`), non-consenting operations not jamming
  subsequent auth on the same challenge, stale-socket frame fencing,
  unsubscribe/replace/reset during signer resolution, idle teardown protection
  while `AUTH` is pending, and repeated `dropRelayPools` session cleanup.
