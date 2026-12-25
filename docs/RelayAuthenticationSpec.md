# Relay Authentication (NIP-42) Spec

> iOS port of the Android `docs/client-rewrite-contracts.md` "Relay
> authentication (NIP-42)" contract (bitchat-android #987). The normative
> rules below are shared by both clients; the *iOS paths* section records
> where the iOS call graph differs from Android's and how the contract
> applies there.

## Overview

Relays in the bundled CSV can require [NIP-42](https://github.com/nostr-protocol/nips/blob/master/42.md)
authentication, leaving BitChat subscriptions and publications rejected
with `auth-required`. Those operations are authenticated with their
originating Nostr identity and retried after the relay accepts the
matching proof.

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
`challenge` tags bound to the connection the challenge came from. Proofs
use the operation's own identity, never a gift-wrap key (a 1059 outer
envelope's ephemeral key cannot authenticate anything).

## Client rules

The client stores each relay's `AUTH` challenge on its current
WebSocket (`RelayPoolKey`: canonical relay URL + Tor stream-isolation
context). A challenge alone does not disclose identity. When that relay
rejects an active subscription (`CLOSED`) or an awaiting-OK publication
(`OK`, false) with the `auth-required:` prefix, the client signs a
kind-22242 proof using the identity explicitly provided by that
operation.

- Geohash chat, presence, notes, channel DMs, and their delivery and
  read receipts use the originating channel's derived identity.
- The separate account/favorites Nostr path (account DMs, hybrid group
  deliveries, favorite notifications, DM relay lists, and opt-in public
  handle publications) uses its persistent account identity.
- Every operation must explicitly provide its authentication signer; an
  absent signer (`nil`) disables NIP-42 authentication rather than
  loading or proving the persistent account key. Anonymous reads (such
  as `.nostrFeed` Home Feed follow reads, remote kind-0 profile lookups,
  and throwaway bridge courier traffic) never authenticate as the
  account.
- A channel operation must never fall back to the account identity when
  its signer is unavailable (fail closed).
- A gift-wrap event carries an explicit originating signer because its
  ephemeral outer key cannot identify the account or channel key.
  Queueing, confirmed sends, reconnect, and retries preserve this
  context.

Only an `OK` with a JSON boolean `true` and the exact proof ID
authorizes retries. (A JSON string `"true"`, a number, `null`, or the
wrong arity is never a successful response.) The client retries only the
rejected subscriptions and publications, once per challenge, with their
original filters (the original REQ bytes), signed event contents, relay
targets, isolation pool, and location-authorization provenance.

Subscription replay resolves its signer before re-checking active
subscription identity/generation, socket ownership, isolation pool, and
network activation so unsubscribe, replacement, disconnect, or panic
wipe during signer resolution cannot replay a removed or superseded
filter. Immediately before publication replay, the signer must still
match the accepted proof, location authorization and TTL must still
hold, and the delivery must still be pending for that relay pool.
Authenticated deliveries remain bounded and pending until a relay
returns an acknowledgement; terminal rejections other than
`auth-required:` are retired.

Repeated challenges, rejected proofs, missing identities, and restricted
membership must not produce retry loops. Each socket allows at most 32
identities and three proof attempts per identity, with challenges
bounded to 4096 characters. Disconnect, release (`dropRelayPools`),
replacement, forged-signature quarantine, and panic discard socket
authentication state immediately; reconnect requires a fresh proof.
Ordinary relays continue to work without authentication.

Authorization is tracked independently for each public key on a relay
connection. Accepting one key's proof must not replay a different key's
requests. Isolation pools (`RelayPoolKey`) keep account DM sockets
separate from geohash, feed, and courier sockets; where a socket carries
multiple keys, NIP-42 tracks each key independently. Authentication does
not grant paid membership or bypass relay access policies.

## iOS paths

iOS wires `authenticationIdentity` (the originating signer) explicitly
at every `NostrRelayManager.subscribe` / `sendEvent` /
`sendEventImmediately` call site:

| Path | Signer | Android counterpart |
|------|--------|---------------------|
| Account DMs, hybrid group packets, favorite notifications, their acks (`NostrTransport` via `sendEventAuthenticated` / `sendEventImmediatelyAuthenticated`) | the originating signer (`senderIdentity`: account identity on `.nostrDM`, per-geohash identity on `.nostrGeo`) | `NostrTransport` send sites |
| Account DM inbox (`chat-messages`) & kind-10050 DM relay list (`GeohashSubscriptionManager`) | the persistent account identity | `NostrBackgroundRuntime` account subscriptions |
| Geohash channel chat & geohash sampling (`GeohashSubscriptionManager`) | the channel's derived identity | `NostrClient.subscribeGeohashChannel` / `NostrBackgroundRuntime` |
| Channel-DM gift-wrap mailboxes (`GeohashSubscriptionManager.subscribeGeoDM` / `replaceNostrMessageHandlingSubscription`) | the channel's derived identity (the mailbox key) | `NostrBackgroundRuntime` geohash DMs |
| Public geohash messages (`ChatPublicConversationCoordinator.sendPublicRaw`, `GeohashSubscriptionManager.sendGeohash`) | the signing channel identity | `NostrClient.sendGeohashMessage` |
| Place Feed / Location notes (`LocationNotesDependencies.live` + `BoardManager`) | channel identity lazily derived from the filter/event `g` tag (or matching opt-in public handle when signed by that key); tag-less events fail closed (`nil`) | `LocationNotesInitializer` |
| Geohash presence (`GeohashPresenceService`) | lazily derived from the event's `g` tag (honors `requiresLocationAuthorization`) | `NostrRelayManager.sendGeohashEvent` |
| Opt-in public-handle publishes (`HomeFeedDependencies.live.sendDefaultRelays`, `NostrProfileStoreDependencies.live.sendEvent`, `GatewayService` own held `.publicHandle` mirror) | persistent account identity only when `event.pubkey` matches that identity | — |
| Public reads (`HomeFeedDependencies.live.subscribeDefaultRelays` / `subscribeGeoRelays`, `NostrProfileStoreDependencies.live.subscribe`) | **deliberately none (`nil`)**: `.nostrFeed` and follow-list reads stay unauthenticated so follow graphs and profile lookups are never linked to the persistent account key | Anonymous observations |
| Mesh gateway uplink (`ChatViewModelBootstrapper.configureGateway`) | lazily derived from the carried event's `g` tag — this device's channel identity; NIP-42 authorizes the connection, not the carried event's author | — |
| Mesh-bridge rendezvous (`ChatViewModelBootstrapper+BridgeAndRadio`) | the local cell's `bridge\|`-derived rendezvous identity | — |
| Bridge courier drops (`BridgeCourierService`, `ChatViewModelBootstrapper.configureBridgeCourier`) | **deliberately none (`nil`)**: drops use throwaway keys and rotating recipient tags, so proving any stable key would link the traffic they protect; `auth-required:` stays terminal (fail closed) | — |

`resetForPanicWipe()` discards all socket authentication state, every
subscription's originating signer and generation, confirmed sends,
queued sends, and awaiting-OK authenticated deliveries, so post-wipe
operations never ride proofs signed by pre-wipe keys.

## Testing

- `NostrRelayAuthenticationTests` (Swift Testing) — the kind-22242 proof
  golden vector (the literal NIP-01 id `7bd62f9e…`, shared with the
  Android suite) and the per-identity state machine + per-socket session
  semantics, including challenge rotation, denied-proof termination,
  per-key isolation, and revoked operation removal.
- `NostrRelayManagerTests` (XCTest, the `test_relayAuth_*` cases) — the
  manager against a mock relay: channel vs. account keys, independent
  proofs and retries for two keys on one relay, fail-closed unavailable
  signers, omitted-signer anonymous subscriptions, confirmed-send
  (`sendEventImmediately`) authentication vs. unauthenticated courier
  fail-closed, reconnect with a fresh challenge, location-permission
  revocation, malformed frames, authenticated-replay revalidation
  (reset during replay, revoked/replaced signers, reset/unsubscribe/
  replacement during signer resolution), and repeated relay-pool release
  session cleanup.
- `NostrTransportTests` (Swift Testing) — verifies that both confirmed
  and queued gift wraps carry their originating account or channel
  signer rather than the ephemeral outer wrap pubkey.
- `NostrRelayLiveAuthProbe` (XCTest) — the opt-in live probe, skipped
  unless `BITCHAT_NOSTR_LIVE_RELAY` is provided. It uses the production
  relay manager with a derived identity for a clearly synthetic channel
  in disposable test storage, requires the chosen secure relay to appear
  in the repo's bundled CSV, and verifies `auth-required`, a matching
  accepted proof, and `EOSE` on the retried subscription. It publishes
  no messages (an outbound `EVENT` fails the probe). Run it only when
  live access to the selected relay has been authorized:

  ```sh
  BITCHAT_NOSTR_LIVE_RELAY='wss://<relay-from-csv>' \
    swift test --filter NostrRelayLiveAuthProbe
  ```
