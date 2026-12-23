# bitchat Protocol Whitepaper

**Date: December 2026**

---

## Abstract

bitchat is a decentralized, peer-to-peer messaging application for secure, private, censorship-resistant communication that works with or without the internet. Nearby devices form an ad-hoc Bluetooth Low Energy (BLE) mesh; distant peers are reached over the Nostr protocol when a connection exists. A layered store-and-forward stack — a persistent sender outbox, opportunistic couriers with a spray-and-wait copy budget, gossip-synced public history, and Nostr relay mailboxes — delivers messages to peers who are out of range at send time. This document describes the protocol and its delivery guarantees as implemented.

---

## 1. Design Goals

* **Confidentiality:** all private communication is end-to-end encrypted; intermediate nodes and couriers carry only opaque ciphertext.
* **Authentication:** peers are identified by cryptographic keys; announcements are signed and verified.
* **Resilience:** the network functions in lossy, low-bandwidth, partitioned environments with churning membership.
* **Eventual delivery:** a message to an out-of-range peer should still arrive — relayed by the mesh, carried by a moving person, or resting on an internet relay — within a bounded retention window.
* **Configurable persistence & ephemerality:** fresh 2.x installs start in **Everyday Mode**, sealing private DM and group timelines at rest (`private-chats.sealed`) under a Keychain-held ChaCha20-Poly1305 key; **Stealth Mode** keeps conversation timelines in RAM only (and 1.x upgrades preserve their prior RAM-only posture until the user chooses a mode). Everything persisted by the app and store-and-forward stack dies with the panic wipe. Accepted media files are protected by the platform's data-protection class and bounded by a storage quota and 7-day age limit.

## 2. Architecture Overview

Two transports implement a common `Transport` interface and are coordinated by a `MessageRouter`:

* **BLE mesh** — every device is simultaneously a GATT central and peripheral, relaying packets in a controlled flood. No infrastructure, pairing, or accounts.
* **Nostr** — private messages to mutual favorites travel in standard **NIP-17 / NIP-44 v2 / NIP-59** gift-wrapped encrypted envelopes alongside BitChat's legacy `v2:` format for backward compatibility (§5.3), over Tor by default where enabled, bridging separate meshes through the internet.

The router prefers a live mesh link, falls back to Nostr, and engages the courier system when neither can deliver promptly.

## 3. Identity

Each device holds two long-term key pairs in the Keychain:

* a **Curve25519 static key** for Noise key agreement — its SHA-256 fingerprint is the peer's stable identity, and
* an **Ed25519 signing key** for packet signatures.

On the mesh, peers appear under a short 8-byte peer ID. That ID is **not ephemeral**: it is the first 8 bytes of the SHA-256 fingerprint of the device's Noise static key, so it is stable across sessions, reboots, and reinstalls that preserve the keychain, and it changes only when the identity itself is replaced by a panic wipe. Favoriting pins the full Noise public key so identity survives across sessions. Mutual favorites also exchange Nostr public keys for the internet path. Optional QR verification binds a nickname to a fingerprint in person.

A device vouches for the contacts its user verified. While a verified contact is in mesh range, the device sends it, inside their Noise session, attestations for up to 16 of the user's other most recently verified contacts, at most once per contact per 24 hours. Each attestation holds the vouched contact's fingerprint, its Ed25519 signing key and a timestamp, under a signature from the sender's Ed25519 signing key. A receiver counts a vouch for 30 days, and only from a sender it verified itself; it then marks the vouched contact as vouched, a weaker mark than verified. Each verified contact therefore learns who else the user verified. Vouching is on by default in Everyday Mode and can be turned off in Settings. It never runs in Stealth Mode, toward a blocked contact, or about one (§8).

Signed announcements additionally carry the nickname, the Noise static public key, and the Ed25519 signing public key in cleartext (§4.5), so a passive receiver in radio range can link a device across time and place regardless of the peer ID. Unlinkable presence is not a property this protocol currently provides; see §9.

## 4. BLE Mesh Layer

### 4.1 Packet Format

A compact binary header (version, type, TTL, timestamp, flags) is followed by an 8-byte sender ID, an optional 8-byte recipient ID, the payload, and an optional Ed25519 signature. Version 2 packets may carry an explicit source route. Signatures exclude the TTL byte so relays can decrement it without invalidating them.

Only `noiseEncrypted` and `noiseHandshake` packets are padded, toward a 256-byte stride of buckets `[256, 512, 768, 1024, 1280, 1536, 1792, 2048]` (`MessagePadding`); every other type — public messages, announcements, board posts, group messages, fragments, files, and voice frames — goes out at its natural length. Padding is PKCS#7-style with pad bytes equal to the pad length (1–255 bytes), covering every frame length up to 2,048 bytes without gaps. Frames larger than 2,048 bytes and non-Noise packet types are emitted at their natural length.

### 4.2 Flood Control

Relaying is a deterministic controlled flood tuned by local connection degree:

* **TTL:** packets originate with TTL 7. Relays clamp: dense graphs (≥ 6 links) cap broadcast TTL at 5; thin chains (≤ 2 links) relay at full incoming depth.
* **Deduplication:** an LRU seen-set (1000 entries, 5-minute expiry) keyed by sender, timestamp, type, and a digest of the rest of the packet that relays leave unchanged (version, recipient, route, payload, signature) drops duplicates. The set is filled before a packet is authenticated, so the key covers everything authentication covers: a copy with a stripped signature, another recipient or another route is a different packet, and the real one is still accepted and relayed. TTL and the sync-replay flag are outside the key, because relays change them. On a node with three or more connected peers, a scheduled broadcast relay is cancelled when another neighbour relays the same packet first. Fragments and live voice frames are never cancelled.
* **Jitter:** relays wait a random 10–220 ms (wider when dense) so duplicate suppression wins often.
* **Fanout subsetting:** broadcast messages are re-sent to a deterministic, message-ID-seeded subset of links (~log₂ of degree) rather than all of them; announces, fragments, sync packets, and live voice frames use full fanout. Every link and peer that already delivered the packet is excluded (split horizon).
* **Directed traffic** (handshakes, private messages, courier envelopes) relays deterministically with TTL − 1 and tight jitter, and is never subset.

### 4.3 Routing

Announcements carry up to 10 direct-neighbor IDs, giving each node a shallow topology map (60 s freshness). When a bidirectionally-confirmed path exists, packets are source-routed along it; otherwise — and whenever a route fails — delivery falls back to flooding.

### 4.4 Fragmentation

Packets exceeding the link MTU split into ~469-byte fragments (8-byte fragment ID, index/total header) that relay independently and reassemble at each receiving node (128 concurrent assemblies, 30 s timeout, 1 MiB cap). A reassembled packet addressed to another peer is not processed: its fragments carry it onward.

### 4.5 Presence

Signed announcements propagate multi-hop: every 4 s while isolated, backing off to ~15–30 s (jittered) when connected. A verified announce retains a peer as *reachable* for 60 s after last contact. Connection scheduling is RSSI-gated with duty-cycled scanning to bound battery drain.

## 5. Encryption

### 5.1 Live Sessions: Noise XX

Connected peers establish sessions with the Noise `XX` pattern (Curve25519 / ChaCha20-Poly1305 / SHA-256), providing mutual authentication and forward secrecy. All private payloads — messages, delivery acks, read receipts — ride inside the session as typed ciphertext. Intermediate relays see only opaque `noiseEncrypted` packets.

### 5.2 Offline Seals: Noise X + One-Time Prekeys

Courier envelopes are sealed with the one-way Noise `X` pattern; the sender's identity is authenticated inside the ciphertext. When a verified **one-time prekey bundle** has been gossiped by the recipient (`PrekeyBundleStore` / `LocalPrekeyStore`), the envelope is sealed to an ephemeral Curve25519 one-time prekey, providing **forward secrecy** once the recipient consumes and deletes that prekey (after a bounded 48-hour redelivery grace window). When no prekey bundle is cached for the recipient, sealing falls back to the recipient's *static* key without forward secrecy.

### 5.3 Nostr Path

Private messages over Nostr support **both** standard **NIP-17 / NIP-44 v2 / NIP-59** encrypted envelopes (for interoperability with standard Nostr clients and linked-device self-copies) and BitChat's legacy `v2:` XChaCha20-Poly1305 format for backward compatibility with older BitChat clients. In both formats, an unsigned inner rumor (kind 14) is encrypted inside a sender-signed seal (kind 13), which is encrypted again inside an outer gift wrap (kind 1059) signed by a one-time key, so the event names neither the stable sender identity nor the content.

The outer `p` tag exposes the recipient's Nostr public key to relays; the plaintext and stable sender identity remain inside authenticated ciphertext. What a relay learns about the sender then depends on the connection: a client asks each relay for its own wraps by public key, so a wrap published on that connection would name its sender. BitChat publishes wraps and receipts on a separate connection that carries no subscription, and wraps addressed to the sender's own key (copies for linked devices) on a third. With Tor routing enabled, each of these connections has its own circuit, so a relay cannot tell from its connections which account sent a wrap. With Tor turned off, all of them come from one IP address, and a relay can link a wrap to the account that reads its inbox from that address. In both cases a relay sees when a wrap arrives, so a receipt that follows a delivered wrap within seconds still lets it guess the two parties. When Tor routing is enabled, `TorURLSession` assigns distinct RFC 1929 SOCKS5 circuit-isolation contexts across Nostr relays, relay directories, Blossom media, Cashu mints, and push gateway traffic. Neither Nostr envelope format provides forward secrecy against later compromise of the recipient's static Nostr private key.

## 6. Store and Forward

Four mechanisms cover the "recipient is not here right now" problem. All persisted state is wiped by panic mode.

### 6.1 Sender Outbox

Private messages without a prompt route are retained per peer (100 messages/peer, 24 h TTL) and re-sent on reconnect events until a delivery or read ack clears them, or a resend cap (8 attempts) drops them with visible failure. The outbox persists to disk sealed under a ChaChaPoly key held only in the Keychain, so queued mail survives an app kill without ever storing plaintext.

### 6.2 Couriers

When no transport can deliver promptly, the message is sealed (§5.2) into a **courier envelope** and handed to up to 3 connected peers who may physically encounter the recipient:

* **Opaque addressing.** The only routing information is a 16-byte rotating recipient tag — an HMAC of the recipient's static key and the UTC day — computable solely by parties who already know that key. Couriers learn neither sender, recipient, nor content, and a party that does not know the key cannot tell that two days' tags belong to one recipient. When the internet bridge parks envelopes on Nostr relays, a relay could still relate tags that one connection asks for together. So each connection asks for the tags of one UTC day only, a device's own tag travels apart from the tags it watches for nearby peers, and envelopes are published on a connection that asks for nothing. With Tor routing enabled, each of these connections has its own circuit. With Tor turned off they share one IP address, and a relay can link a device's tags across days and link the envelopes it publishes to the tags it watches. In both cases the tags a device watches for nearby peers on one day share a connection, so a relay sees that they are watched together, and connections that open or change at the same moment can be related by timing.
* **Trust tiers.** Mutual favorites may deposit 5 envelopes each; any peer with a signature-verified announce may deposit 2, into a bounded pool (20 of 40 slots) that can never crowd out favorites' mail. Envelopes are capped at 16 KiB and 24 h; overflow evicts oldest verified-tier mail first.
* **Deposit retry.** Queued messages are re-deposited whenever a new eligible courier connects, until 3 distinct couriers carry the message or it expires.
* **Spray and wait.** Envelopes carry a copy budget (initially 4, capped at 8). A courier meeting another eligible courier hands over half its remaining budget, so mail diffuses through a moving crowd instead of riding one person. Budgets, spray history, and carried mail persist across app restarts (iOS file protection).
* **Handover.** On a verified *direct* announce from the recipient, matching envelopes are delivered over the live link and removed. On a verified *relayed* announce, a copy floods toward the recipient as a directed packet while the carried original stays put, throttled to one attempt per envelope per 10 minutes.
* Receivers dedup by message ID, so redundant copies and the retained outbox original are harmless. Couriered mail from blocked senders is dropped at decryption time.

### 6.3 Public History (Gossip Sync)

Public broadcast messages are cached (1000 packets) and reconciled between peers every ~15 s using compact GCS filters: each side advertises what it holds, the other returns what is missing. Messages stay sync-able for **6 hours** and the cache persists to disk, so a device that walks between two partitions — or relaunches later — serves the room's recent history to whoever missed it. Fragments and file transfers keep a short 15-minute window.

### 6.4 Nostr Mailboxes

BitChat private envelopes rest on Nostr relays; clients re-subscribe to `kind 1059` gift wraps with a **72.5-hour** NIP-59 inbox lookback on reconnect (`24 h` accepted rumor window + `48 h` NIP-59 outer gift-wrap back-dating + `2 × 15 m` clock skew, `TransportConfig.nostrNIP59SubscribeLookbackSeconds`), covering the both-devices-offline case for mutual favorites and linked devices whenever either side touches the internet.

## 7. Application Layer

* **Public chat** — signed broadcast messages within the mesh, backed by the gossip-synced history above.
* **Private chat** — end-to-end encrypted messages with delivery and read receipts, over mesh, courier, or Nostr.
* **Location channels** — geohash-scoped public rooms carried over Nostr relays for regional chat beyond radio range.
* **Favorites** — the mutual-trust relationship that unlocks Nostr delivery and the larger courier quota.
* **Media** — files and images fragment over the mesh (1 MiB cap, automatic validation before anything touches disk); couriers carry text only.
* **Panic wipe** — clears identity keys, favorites, carried courier mail, the sealed outbox, and archived public history.

> **2.1 & 2.2 Application and Radio Features:** Beyond the core BLE mesh and Nostr transport protocol above, BitChat 2.1 shipped encrypted Private Groups (`GroupProtocol`), opt-in Offline Crew Mode (RAM-only encrypted GPS pins, check-ins, and copy/paste Crew invite links), Blossom end-to-end encrypted remote media (per-file AES-256-GCM for photos and voice notes in remote 1:1 DMs and voice notes in private groups), Push-to-Talk audio, an optional Cashu ecash wallet over Tor, passphrase-encrypted identity backups (`IdentityRecoveryKit`, 600,000 PBKDF2-HMAC-SHA256 iterations) and short-lived copy/paste encrypted device-linking codes protected by a 24-character pairing code (`DeviceLinkingService`), and opt-in zero-knowledge Background Notifications (Everyday Mode only). BitChat 2.2 adds the **Tri-Band Radio Fabric** layered around BLE (`TriBandRadioCoordinator`): Band 1 opt-in Ultra Wideband (`NearbyInteraction`) indoor Crew Radar ranging and Noise-bound 6-digit SAS Point-to-Verify, Band 2 opportunistic AEAD direct P2P Wi-Fi (AWDL/Bonjour) local media bursts with automatic BLE fallback, and Band 3 an opt-in BLE-attached LoRa bridge (Meshtastic PhoneAPI and RNode KISS) with duty-cycle admission control. For full protocol, operational, and privacy details, see [docs/TRI-BAND-RADIO.md](docs/TRI-BAND-RADIO.md), [PRIVACY_POLICY.md](PRIVACY_POLICY.md), and [docs/privacy-assessment.md](docs/privacy-assessment.md).

## 8. Security Considerations

* **Relay nodes** cannot read private traffic; they forward opaque ciphertext. Padding applies to Noise frames only (§4.1), so other packet types relay at their natural length.
* **Couriers** are quota-bounded mailbags. A malicious courier can drop mail (redundant copies and deposit retry mitigate this) but cannot read it, link it across days, or amplify it — copy budgets are capped and every envelope is validated against size and lifetime policy on deposit.
* **Flooding abuse** is bounded by TTL clamps, deduplication, per-depositor quotas, connect-rate limits, and announce-rate limiting.
* **Replay** of public broadcasts is bounded by the 6-hour acceptance window plus deduplication; private payloads are protected by Noise nonces.
* **Metadata is the weakest part of this design, and the peer ID does not help.** The 8-byte sender ID in every packet header is derived from a never-rotating key (§3), and announcements publish the static keys and nickname in cleartext, so a passive listener can enumerate participants and follow a device between places. Announcements also carry up to ten direct-neighbor IDs (§4.3), which hands a single sniffer the local adjacency graph. Origin packets leave at the default TTL, so hop distance identifies the originator. Daily-rotating courier tags do limit correlation of carried mail, and Nostr traffic can ride Tor. Addressing the radio-layer exposure is future work (§9).
* **A vouch is evidence its receiver can pass on.** Attestations (§3) are signed with the sender's long-term key, so a verified contact who turns hostile, or whose device is taken, holds proof that the sender verified up to 16 other identities, and anyone who knows the sender's public signing key can check it. A vouch that was sent cannot be withdrawn; it stops counting 30 days after the last one. Authenticating vouches by the Noise session alone would make them deniable, but it changes the wire format between deployed peers.
* **No forward secrecy for static-key fallback courier mail or Nostr private envelopes** (§5.2–5.3) means compromise of a recipient's static key can expose retained ciphertext not sealed under a consumed one-time prekey.

## 9. Future Work

* Couriered media beyond the 16 KiB text cap.
* Probabilistic relay and edge-of-network TTL boosting for very dense and very sparse graphs.
* Multi-hop courier routing informed by encounter history.
* **Rotating on-air identity.** Epoch-rotating peer IDs, with static-key disclosure moved inside the encrypted handshake and mutual favorites recognising each other through a tag derived from their shared secret, so presence stops being linkable across sessions (§3, §8).
* **Padding for non-Noise packet types** beyond the 256-byte Noise stride (§4.1).
* Making the neighbor list in announcements optional, or restricted to authenticated links (§4.3).

---

*This document describes the protocol as implemented in the current release. The implementation is free and unencumbered software released into the public domain.*
