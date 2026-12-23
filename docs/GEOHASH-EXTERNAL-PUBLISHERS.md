# Publishing to a geohash channel from outside the app

For tools that send kind 20000 events into a geohash channel. It describes what the iOS and Android clients currently do; it is not a protocol guarantee.

## The event

- kind `20000`, signed, with a `["g", "<geohash>"]` tag (lowercase)
- optional `["n", "<nickname>"]` and `["t", "teleport"]`

Clients subscribe to **one exact cell**. An event tagged `dr5rsj7` is not shown in `dr5rsj`, or the other way round, even if both cells select the same relays.

Android users can turn on a proof-of-work filter (off by default). With it on, chat messages without sufficient NIP-13 work are dropped.

## Which relays to publish to

Publishing to a fixed set of popular relays is usually not enough. Each client talks only to the 5 relays nearest to the cell:

1. Decode the geohash to the centre of the cell.
2. Sort the relay directory by great-circle distance to that point, ties by host name.
3. Treat `host` and `host:443` as the same relay.
4. Take the first 5 and use `wss://`.

There is no distance limit.

## iOS and Android use different directories

| Client | Directory loaded at runtime |
|---|---|
| iOS | [`relays/online_relays_gps.csv`](https://github.com/permissionlesstech/bitchat/blob/main/relays/online_relays_gps.csv) in `bitchat`, a reviewed copy |
| Android | [`nostr_relays.csv`](https://github.com/permissionlesstech/georelays/blob/main/nostr_relays.csv) in `georelays`, `main` |

Both are refreshed about once a day and fall back to a cached or bundled copy. The two lists overlap only partly, so the 5 relays can differ a lot. On 23 December 2026, `dr5rsj` had 1 relay in common.

**To reach both clients, compute the 5 nearest relays from each list and publish to the union.** Recompute regularly; do not hard-code the result.

## Sparse and remote cells

Because there is no distance limit, a cell in the ocean or a thinly covered region still gets 5 relays, possibly thousands of kilometres away. For `s0000` they were more than 4,500 km away. Selection does not check whether those relays answer, so publish success should be judged by the relays' `OK` responses, not by the channel existing.

If no directory can be loaded at all, do not assume clients are listening on well-known default relays: iOS refuses to fall back to them for geohash messages.

## No delivery guarantee

Kind `20000` is ephemeral in [NIP-01](https://github.com/nostr-protocol/nips/blob/master/01.md): relays are not expected to store it. Clients ask for roughly the last hour when they subscribe, but a relay that stored nothing has nothing to replay. A client that joins a few minutes late may never see the message.

A relay's `OK` means the relay accepted the event, not that anyone received it.
