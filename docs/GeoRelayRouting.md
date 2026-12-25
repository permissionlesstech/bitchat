# Geographic relay routing (target contract)

> **Rollout note:** This document describes the target geographic routing and
> directory-refresh contract. iOS refreshes from bitchat's reviewed directory at
> `permissionlesstech/bitchat`, `main`, `relays/online_relays_gps.csv`, while
> Android `main` still reads the upstream `permissionlesstech/georelays`
> directory until the Android rollout ([bitchat-android#1011](https://github.com/permissionlesstech/bitchat-android/pull/1011))
> lands. Cached/bundled data remains usable when a refresh fails, and different
> directory sources or versions can produce different relay sets during rollout,
> so external publishers targeting both clients today should account for both
> directory sources.

## Relay selection and recovery

Decode the channel geohash to its center, order unique relay URLs by great-circle
distance, and break equal-distance ties by relay URL. Route to the current
bounded set of five nearest relays (or all entries if fewer exist; a zero count
selects no relay). Wider backup routing beyond five relays is deferred to a
follow-up evaluated against reachable overlap and per-feature connection budgets.

Retry failed geographic relay connections with exponential backoff capped at
five minutes (iOS adds jitter); DNS and handshake failures schedule cooldown
recovery while the pool retains active subscription or non-expired send intent.
WebSocket pings detect silent connections. If all candidates are unreachable,
keep retrying while intent remains active and retain bounded in-memory pending
writes; there is no unbounded directory scan. Pending writes are best effort,
not a persistent outbox or relay acceptance guarantee.

## Directory refresh

On replacement of the directory, recompute every active geographic subscription
and pending/in-flight geographic publication with the same routing rule.
Preserve filters, subscription IDs, handlers, isolation contexts, and signing
identities. Close removed subscription targets and send the original REQ to new
targets. Reconnecting a removed socket or handling a late REQ write failure on
a shared socket must not restore an obsolete REQ. Retain non-geographic/private-message
routing.

Retarget pending and in-flight geographic deliveries to the new set and exclude
destinations already written successfully. Retire obsolete geographic sockets
once no subscription or non-expired pending delivery still needs them;
shared/default sockets remain.
