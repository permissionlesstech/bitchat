# Publishing to a geohash channel from outside the app

For tools that send kind 20000 events into a geohash channel. It describes what the iOS and Android clients currently do; it is not a protocol guarantee.

## The event

- kind `20000`, signed, with exactly one `["g", "<geohash>"]` tag (lowercase)
- non-empty content
- optional `["n", "<nickname>"]` and `["t", "teleport"]`

Clients subscribe to **one exact cell**. An event tagged `dr5rsj7` is not shown in `dr5rsj`, or the other way round, even if both cells select the same relays.

Use a separate key for each cell. Reusing one key links those locations.

A relay accepting an event does not mean the apps show it. Both have a spam filter, on by default, that hides messages per sender beyond:

- a burst of 6 messages, then 1 every 10 seconds
- 1,200 characters per minute
- 2 links or bare domains per minute
- repeated or near-identical text

The filter also compares messages from different senders. If one client receives the same text in four cells under four different keys within 10 minutes, it can hide the fourth copy.

Android users can also turn on a proof-of-work filter (off by default). With it on, chat messages without sufficient NIP-13 work are dropped.

## Which relays to publish to

Publishing to a fixed set of popular relays is usually not enough. Each client talks only to the 5 relays nearest to the cell:

1. Require a geohash of 1 to 12 lowercase base32 characters and decode it to the centre of the cell.
2. Normalise each directory entry: drop the scheme and a port of 443, keep any other port, lowercase the host, remove duplicates.
3. Sort by great-circle distance to the centre, ties by the normalised `host` or `host:port`.
4. Take the first 5 and use `wss://`, including any remaining port.

## iOS and Android use different directories

| Client | Raw CSV | How the file changes |
|---|---|---|
| iOS | [`online_relays_gps.csv`](https://raw.githubusercontent.com/permissionlesstech/bitchat/refs/heads/main/relays/online_relays_gps.csv) (copy in `bitchat`) | when a reviewed update is merged (proposed weekly) |
| Android | [`nostr_relays.csv`](https://raw.githubusercontent.com/permissionlesstech/georelays/refs/heads/main/nostr_relays.csv) (`georelays`) | daily |

Both apps fetch their file about once a day and fall back to a cached or bundled copy. The two lists overlap only partly, so the 5 relays can differ a lot.

**To reach both clients, compute the 5 nearest relays from each list and publish to the union.** Recompute regularly; do not hard-code the result.

## Unreachable relays

There is no distance limit, so a cell in the ocean or a thinly covered region still gets 5 relays, possibly very far away. Selection does not check whether they are reachable. The lists can contain hosts that may not be reachable from the public internet (such as some `.ts.net` names) or that require NIP-42 authentication, which the apps do not support.

Neither app listens on default relays for geohash channels, so publishing there as a fallback does not reach readers.

## No delivery guarantee

Kind `20000` is ephemeral in [NIP-01](https://github.com/nostr-protocol/nips/blob/master/01.md): relays are not expected to store it. Clients ask for roughly the last hour when they subscribe, but a relay that stored nothing has nothing to replay. A client that joins a few minutes late may never see the message.

A relay's `OK` means the relay accepted the event, not that anyone received it.

For posts that should stay available, the apps use `kind 1` location notes instead.
