# Direct BLE rotating presence trial

This is a proposed interoperability profile. The build switches default to off on both platforms. Set `TransportConfig.rotatingPresenceEnabled` on Apple platforms and `RotatingPresence.enabled` on Android in coordinated test builds. Both sides must opt in. Turning the switches off restores legacy emission.

**There is no anonymity gain while v1 is active.** Discovery, ordinary packet headers and routing still expose stable identifiers. A nearby observer can link the extra frame to the same connection. Disabling v1, discovery among strangers, favourite lookup before a handshake and migrating durable message identities require a separate design review.

## Rules for the trial

1. Complete a normal Noise handshake. Keep all existing static-key and stable peer ID checks. A public capability bit cannot enable transmission.
2. In encrypted peer state `0x21` version 1, append optional TLV type `03`, length `4c`. Its 76 bytes are the big-endian epoch (4), alias (8) and Ed25519 signature (64). Sign ASCII `bitchat-peerid-binding-v1` followed by the epoch, alias and the 32-byte local Noise static public key. Use the signing key corresponding to the public key in the same peer state. The static key is implicit. The verifier reconstructs the message with the exact authenticated remote static key for that generation. Legacy readers skip the extension. The binding never enters a durable pin or the equality check for an existing proof.
3. The epoch is the unsigned 32-bit count of whole hours since the Unix epoch. Accept the current epoch and its immediate neighbours. Advance monotonically within a generation. Derive the alias from the local raw X25519 private bytes using HKDF-SHA256 with empty salt, info `bitchat-peer-rotation-v1` and 32 bytes of output. Take the first 8 bytes of HMAC-SHA256 keyed with that output over ASCII `bitchat-peer-id-v2` followed by the epoch.
4. After a valid offer, send at most one direct hint per local epoch and session generation. Refresh offers during the normal announce cycle for participants. A hint is a version 1, type `2c`, TTL 1 packet whose sender is the alias. The timestamp in milliseconds must fall in the advertised epoch. No recipient, route, signature, geohash, nickname, keys or neighbour list appears. Never flood, fragment, spool or gossip the hint. A rejected write does not consume the epoch.
5. The 76-byte payload has three one-byte-type, one-byte-length TLVs. Type `01` carries the 4-byte epoch, `02` carries eight 8-byte slots and `03` carries only bit 14, encoded `00 40`. No v1 capability set gains bit 14. Derive a 32-byte recognition key with HKDF-SHA256 over the X25519 shared secret, empty salt and ASCII info `bitchat-recognition-v1`. Put the first 8 bytes of HMAC-SHA256 over epoch, sender static public key, recipient static public key and alias in one randomly chosen slot. Fill the other seven with fresh random bytes.
6. Require the already authenticated direct link, current session, signed alias, matching epoch and a directional tag. Record at most one observation per remote epoch. Treat this as an ephemeral hint. It cannot update liveness, a peer list, signing keys, a route, an unread count or delivery state. An early hint is dropped. Duplicate fields and malformed lengths fail decoding. Rekey, session removal and panic clear the observation.

## Direct link and ordering

The initiator returns Noise XX message 3 on the exact physical link that delivered the authenticated message 2. The responder proves that same link on message 3. Both require a direct, unrouted ingress and a current owner. An ordinary handshake fallback can still establish messaging, but the initiator grants no direct proof on fallback. A second connection, a matching device address or a signed announcement alone cannot substitute for that proof.

Send a binding-bearing encrypted peer state as one unpadded, TTL 1 unicast on the proven link. Noise authenticates the envelope, so this direct frame omits the outer signature. A routed or fragmented fallback carries only ordinary peer state, without TLV 03. Accept a binding only on the live authenticated ingress for that generation. Reject low-order key agreements.

Before sending the 98-byte hint, check the negotiated ATT payload limit and require successful admission of this epoch’s binding on the same link. Android waits for GATT completion. Apple checks CoreBluetooth readiness and outstanding writes on the serial BLE queue. Neither retries a stored hint. A later eligible attempt rechecks the generation, link and epoch. Process hints in order behind encrypted state on the owner’s receive queue, outside generic packet handling.

In coordinated debug builds, filter for `BLE presence` on Apple and `PresenceTrial` on Android. Trial events contain only an epoch (or `-`) and an outcome. Check for `binding-sent` before `hint-sent`, then `binding-accepted` before `hint-accepted` on the receiver. Repeat with both BLE roles connected, a temporarily busy link, and an hourly rollover. A duplicate should report `hint-duplicate`. A write rejected for backpressure must allow another attempt. Do not retain unfiltered logs.

## Shared acceptance vector

All inputs below are public synthetic test fixtures. Use consecutive bytes `01..20` (hex, inclusive) as both the sender's X25519 private bytes and Ed25519 seed for this example only. The receiver's X25519 private bytes are `29..48`. The epoch is 100 and the timestamp is 360000000 ms. The directional tag is `7a9ee8c49eef3473`. Only this fixture places the tag first and uses `00..37` as padding.

The signed binding value is shown below. Verify the signature against the canonical message. A signer with a randomized nonce may emit another valid signature.

```text
00000064f7c08c528506a3745b1235d4fd4ff0bdef76007578dc83141e34a2014f249aeb5df3e50c7d30199b2fe1c92f7a3674a6170a1b8db3e9213aeac6fa3690fb4b5e7e4432ca69d28a0e
```

Both direct receivers accept this unpadded frame under the binding above.

```text
012c010000000015752a0000004cf7c08c528506a37401040000006402407a9ee8c49eef3473000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363703020040
```

The earlier TTL 3 fixture from Android PR #862 exercises the generic codec only. Its timestamp and TTL intentionally fall outside this direct profile.

## Before enabling by default

With test identities, verify Apple to Android and Android to Apple on physical devices. Include a legacy peer, a third device that must receive no relayed hint, a busy link, an hourly boundary with skew in both directions, reconnect, rekey and panic. Check that normal DMs, receipts, contact pins and media still work and that no second peer appears. Capture no real user identifiers. Agree on the profile and review the results on both platforms before changing the defaults.
