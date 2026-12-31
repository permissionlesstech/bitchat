# bitchat Privacy Policy

*Last updated: December 2026*

## Our Commitment

bitchat is designed for private, account-free communication. This policy describes what the app keeps on your device, what it sends when you use mesh or optional internet features, what our optional push notification gateway retains, and how long data can remain.

## Summary

- **No accounts or project-operated messaging servers** — Bluetooth mesh is peer-to-peer; optional internet messaging uses public or user-selected Nostr relays. If you opt in to Background Notifications in Everyday Mode, a minimal content-blind push gateway operated by **Permissionless Tech** (`https://bitchat-push.fly.dev`) stores your Nostr public key and Apple Push Notification (APNs) device token so encrypted message alerts can wake your device.
- **Tor on by default** — Optional internet traffic (Nostr relays, Blossom media, Cashu mints, and push gateway registration) routes over Tor by default in both Everyday Mode and Stealth Mode unless you explicitly disable Tor in Everyday Mode's Connectivity settings.
- **No analytics, advertising, telemetry, or tracking** — the app does not contain an analytics or advertising SDK.
- **No sale of data** — Permissionless Tech does not sell user data or build advertising profiles.
- **Open source** — the storage, networking, cryptography, and push gateway described here can be inspected in the source code.

## What bitchat Stores on Your Device

1. **Identity, cryptographic keys, and linked devices**
   - Noise, signing, group, prekey, and optional Nostr identity material is generated locally.
   - Secret keys and linked-device metadata are stored in the system keychain as device-only items. Public keys are shared when required for messaging, verification, groups, or Nostr events.
   - If you use **Backup & Linked Devices**, you can export a passphrase-encrypted Recovery Kit or transfer your identity locally via a short-lived (5-minute) copy/paste encrypted link code (`bitchat://link`) and a 24-character pairing code shown on the primary device. Keys are never uploaded to a Permissionless Tech server.
   - Keys remain until they are rotated, removed by the relevant feature, or erased with panic wipe. Because operating-system keychains can outlive an uninstall, bitchat records a non-secret install marker and deletes surviving app keys before use after a later reinstall.

2. **Nickname, preferences, and relationships**
   - Your nickname, settings, favorites, petnames, read-receipt identifiers, per-peer Nostr interop preferences, and bounded operational metadata are stored locally.
   - Your **private following list** for Home Feed (followed Nostr public keys and optional local aliases) is stored locally in the system keychain; bitchat does not publish a public Nostr `kind 3` contact list.
   - If you opt in to a **Public Handle**, your chosen display name and bio are stored locally and published as a public Nostr `kind 0` profile event on relays. Public Handle is off by default.
   - The share extension can retain one item you choose to share in the app-group preferences for up to 24 hours. The app shows the destination and a preview for review; it does not send the item automatically. The item is cleared when you add it to the composer, cancel, panic-wipe, or it expires.

3. **Private group state**
   - In Everyday Mode with local history enabled, group names, rosters, co-admin lists, creator identity, Crew Mode flag, verified member bindings, and key epoch are sealed with ChaCha20-Poly1305 in Application Support using a device-only keychain key, and per-group symmetric keys are stored in the keychain.
   - In Stealth Mode or when local history is turned off, new and active private group state and group keys stay in RAM only: bitchat removes any saved group file and deletes previously saved keychain keys (`groupStoreEncryptionKey` and `groupKey-*`) as soon as the keychain allows deletion (if the keychain is locked or unavailable during launch or a mode switch, key deletion stays pending and is retried automatically when protected data becomes available or on a subsequent store write). Otherwise, durable group state remains until you leave or remove the group, panic-wipe the app, or remove the app.

4. **Encrypted private chat history and learned 1:1 Nostr routes (Everyday Mode) and disappearing timers**
   - In **Everyday Mode** (the default for fresh 2.x installs), private direct-message and private-group timelines can be saved locally in an encrypted file (`private-chats.sealed`) sealed with ChaCha20-Poly1305 using a device-only key stored in the keychain. Public mesh and location-channel timelines are never written to this file.
   - When both sides participate in a 1:1 direct message or share a mutual favorite in Everyday Mode, cryptographically verified Nostr public-key bindings learned over Noise (`NoisePayloadType.nostrRouteExchange`) can also be saved locally in a bounded ChaCha20-Poly1305-sealed file (`nostr/peer_routes.sealed`, up to 256 routes) under its own device-only keychain key so 1:1 DMs continue over Nostr outside Bluetooth range without fabricating a favorite star.
   - You can set per-conversation disappearing message timers (24 hours, 7 days, or RAM-only ephemeral), turn local history off in Settings (keeping timelines and learned 1:1 Nostr routes in RAM only and deleting both sealed files), or switch to **Stealth Mode** (which disables `nostrRouteExchange` completely, keeps timelines in RAM only, and immediately deletes saved history and learned peer-route files).
   - A disappearing timer is applied by the app, so it can only act while bitchat runs. Messages whose time has passed are removed from the saved file, and their media files from the device, the next time bitchat starts or is woken in the background. While the app stays closed, and on a device that never starts it again, they remain in the encrypted file.
   - Upgrades from 1.x keep RAM-only timelines and routes until you explicitly choose Everyday Mode or enable local history in Settings.
   - Panic wipe deletes both encrypted files and their keychain keys immediately.

5. **Queued and carried private messages**
   - An outgoing private message that has not been acknowledged may remain for up to 24 hours in a bounded, encrypted outbox sealed with ChaCha20-Poly1305 using a keychain key. Both 1:1 and private-group queued-delivery outboxes stay in RAM only whenever Stealth Mode is active or local history is turned off, removing any saved outbox files and deleting their previously saved keychain keys (retrying automatically when protected data becomes available or on a later store write if keychain deletion is temporarily unavailable). Messages queued in a conversation that you set to RAM-only (private or group) are also held in memory only and are not saved to either outbox; if the app closes before they are delivered, this device does not retry them.
   - A device acting as a courier may store a bounded opaque end-to-end encrypted envelope for another user for up to 24 hours. The courier cannot read its message content.
   - A panic wipe deletes all outbox and courier stores.

6. **Recent public mesh messages and notices**
   - Signed public mesh messages may be kept in a protected local gossip archive for up to 6 hours so they can cross mesh partitions and survive a relaunch.
   - Public bulletin-board posts and deletion tombstones persist until the post's author-selected expiry, at most seven days. Both stores are bounded and panic-wipeable.
   - These items are public to the mesh or board where they are posted; they are not confidential messages.

7. **Media attachments**
   - Voice notes and images you send or receive can be stored under Application Support so they remain playable while referenced by the app.
   - Incoming media is subject to a 100 MB quota with oldest-file eviction. All stored media, sent and received, is also deleted once it is more than seven days old, and immediately by panic wipe or app removal.
   - In **Stealth Mode**, or when local history is turned off, bitchat deletes stored media when you make that change, on a graceful app exit, and when the app next opens. On iOS, bitchat also deletes it each time the app moves to the background, so earlier photos and voice notes can show as unavailable when you return. A file that arrives while the app is in the background stays until the next of these points; if the operating system ends a suspended app without running its termination callback, that file can remain on disk until the next launch.

8. **Optional location-channel and Offline Crew Mode state**
   - Your selected geohash channel, bookmarks, teleport flags, and bookmark display names are stored locally so the UI can restore them.
   - Per-geohash Nostr identities are derived locally from a device seed stored in the keychain.
   - bitchat does not persist exact latitude or longitude to disk. In **Offline Crew Mode**, opt-in encrypted crew GPS pins are kept in RAM only (`CrewRadarStore`), expire automatically after each beacon's TTL (default 30 minutes), and are cleared immediately on Stealth Mode, leaving the group, or panic wipe.

9. **Opt-in Background Notifications state (Everyday Mode only)**
   - Your Apple Push Notification service (APNs) device token is stored in the system keychain as a device-only item.
   - While Background Notifications are enabled, the app mirrors your Nostr private key into the app's shared device-only keychain access group and stores minimal display metadata (favorite display names, peer IDs, blocklist, muted conversations, preview/history preferences, bounded delivered/seen event IDs for deduplication, and up to 16 ChaCha20-Poly1305-encrypted notification handoffs retained for at most 24 hours or until opened, with message content omitted whenever local history is disabled) in the app-group container so the Notification Service Extension can decrypt and filter push alerts locally on-device with no network calls.
   - All of this shared extension state is wiped immediately when you disable Background Notifications, activate Stealth Mode, or trigger Panic Wipe.

10. **Optional Cashu ecash wallet**
    - If you use the optional Cashu ecash wallet, bearer ecash proofs, cached mint keyset info, and transaction history are stored locally in protected app storage / keychain. Panic wipe erases the wallet store.

11. **Optional Tri-Band Radio Fabric state (Ultra Wideband, P2P Wi-Fi, and LoRa bridge)**
    - Only your local radio toggles and LoRa region preset (`TriBandRadioSettings`) are stored in local preferences.
    - Ultra Wideband (`NearbyInteraction`) ranging samples for indoor Crew Radar and Point-to-Verify are kept in RAM only and expire automatically after 10 seconds.
    - Direct P2P Wi-Fi bulk transfer keys and single-use Bonjour service tokens are ephemeral, held in RAM only for the duration of a single transfer, and never written to disk.
    - BLE-attached LoRa bridge queues, deduplication windows, and fragment reassembly buffers are kept in RAM only.
    - Panic wipe synchronously tears down active UWB sessions, cancels ephemeral P2P Wi-Fi listeners/transfers, disconnects any paired LoRa radio, clears all RAM buffers, and resets Tri-Band Radio preferences.

## Temporary Session Data

While running, bitchat maintains active connections, routing state, deduplication state, in-memory Offline Crew Mode pins, in-memory UWB ranging samples (10-second expiry), ephemeral P2P Wi-Fi transfer sessions, LoRa bridge queues/reassembly buffers, and bounded in-memory conversation timelines. Closing the app clears active connections, in-memory Crew pins, Tri-Band Radio runtime state, and public in-memory timelines; in Stealth Mode (or when local history is turned off), private timelines and any private or group messages still queued for delivery are also cleared when the app closes, so this device does not retry them later. A copy already handed to a courier or accepted by a relay can still be delivered. Closing the app does not erase the persistent stores listed above.

Media attachments are a partial exception: in Stealth Mode, or when local history is turned off, moving to the background on iOS or a graceful app exit also deletes stored media (if the operating system ends a suspended app without a termination callback, any file received in the background is deleted on the next launch).

## What Is Shared

### With Nearby Mesh Users

Depending on the feature you use, nearby peers can receive:

- Your chosen nickname and public Noise/signing identity material.
- Announce metadata such as supported capability flags and a bounded list of short direct-neighbor identifiers. When the bridge is enabled, an announce can also include its coarse rendezvous geohash cell.
- Public mesh messages, public notices, and group-control packets you intentionally send.
- Private ciphertext addressed to them, or opaque courier ciphertext they agree to carry.
- In Everyday Mode only, after bilateral 1:1 direct-message or mutual-contact consent over an authenticated Noise session, a signed binding of your Noise/Ed25519 identity and Nostr public key (`NoisePayloadType.nostrRouteExchange`) to that specific peer so your 1:1 conversation can continue over Nostr outside Bluetooth range. Never sent or accepted in Stealth Mode or to one-way/unsolicited peers.
- Radio metadata available to the receiver, such as approximate Bluetooth signal strength.

Noise identity keys can persist across sessions; do not treat them as anonymous identifiers. Panic wipe rotates local identity state.

### Over Optional Tri-Band Radio Layers (Ultra Wideband, P2P Wi-Fi, and LoRa)

- **Ultra Wideband (`NearbyInteraction`, opt-in, off by default):** When enabled in Everyday Mode, bitchat exchanges `NIDiscoveryToken` data strictly inside an established Noise XX session (never in cleartext Bluetooth announcements) so nearby peers can measure centimeter-accurate distance and relative direction for indoor GPS-free Crew Radar or speed-of-light **Point-to-Verify** (confirmed with a Noise-bound 6-digit Short Authentication String). UWB ranging is hard-disabled in Stealth Mode.
- **Direct Peer-to-Peer Wi-Fi (AWDL / Bonjour, Everyday Mode):** When enabled in Everyday Mode and sending private encrypted media ≥ 16 KiB (up to 1 MiB) to a Noise-authenticated peer that advertises the capability, sender and receiver negotiate a fresh 256-bit ChaCha20-Poly1305 transfer key and a single-use random 64-bit Bonjour service token (`bc-<16 hex>` on `_bitchat-bulk._tcp`) inside Noise. The receiver proves possession of the key via HMAC-SHA256 before confirming link readiness and streaming ciphertext directly over local peer-to-peer Wi-Fi without internet; the ephemeral Bonjour advertisement stops as soon as the peer connects (no persistent device identifier is advertised) and falls back automatically to Bluetooth LE on decline, connection failure, or timeout. P2P Wi-Fi bursts are hard-disabled in Stealth Mode.
- **BLE-Attached LoRa Bridge (Meshtastic / RNode KISS, opt-in, off by default):** When you enable the LoRa bridge in Everyday Mode and pair an external Bluetooth LE Meshtastic or RNode radio, bitchat relays admitted compact packets (encrypted group SOS/Crew pins, Noise-sealed courier envelopes, compact encrypted DMs, and compact public mesh messages/notices) over your paired LoRa radio under a rolling 60-second airtime budget. Private traffic remains end-to-end encrypted; public mesh traffic remains public to anyone listening on the LoRa channel. The LoRa bridge is hard-disabled in Stealth Mode.

What a LoRa listener can read: a bridge sends each packet whole, and bitchat adds no encryption of its own to the LoRa transmission. Message content stays end-to-end encrypted, but the packet header does not. Anyone who can receive and decode the LoRa channel, kilometers away, can read the packet type, its timestamp, the sender's 8-byte mesh ID, the recipient's 8-byte mesh ID on a private message, the group ID on a group message, and the exact size of the encrypted content (the padding that Bluetooth applies to private messages is not applied over LoRa). A bridge also forwards packets it relays for other people: if someone near you runs a LoRa bridge, packets your device sends over the Bluetooth mesh can be re-broadcast over LoRa by their device even if you never enabled LoRa yourself.

### With Private Group Members (Including Offline Crew Mode)

Private group members receive the group's name, roster, co-admin list, key epoch, and encrypted group traffic needed to participate. Group messages are confidential to devices holding the current group key, subject to the security of those devices and members.

If a private group uses **Offline Crew Mode** and you explicitly opt in to share your Crew Radar pin or attach your location to a Crew Check-In (Safe, Moving, Meetup, SOS):

- Your device transmits exact GPS coordinates (latitude and longitude to microdegree precision), accuracy in meters, optional compass heading, optional battery percentage, and a beacon lifetime (default 30 minutes) inside an end-to-end encrypted, sender-signed `GroupMessageEnvelope` (ChaCha20-Poly1305 under the current group key).
- Encrypted group packets are broadcast over nearby Bluetooth mesh and fanned out over Nostr (inside per-member `kind 1059` gift wraps) so offline or remote group members can receive them. Only devices holding the current group key can decrypt the coordinates; Nostr relays and the push gateway cannot read them.
- Crew Check-In status text (for example, `"Safe · 85%"`, without coordinates) is appended to the private group chat timeline.
- Crew location capture and transmission are strictly opt-in per group and hard-disabled in Stealth Mode.

### With the Optional Push Notification Gateway (Operated by Permissionless Tech)

Background Notifications are **off by default**, available only in Everyday Mode, and always disabled in Stealth Mode.

If you enable Background Notifications:

- **Operator and infrastructure:** The default push gateway (`https://bitchat-push.fly.dev`) is operated by **Permissionless Tech** on Fly.io (with optional multi-region machines replicating registrations and unregistration tombstones over Fly's encrypted private 6PN network). App Store builds are pinned to this gateway because Apple APNs only accepts push notifications signed with the app publisher's Apple Developer key.
- **What is sent and stored:** Your device sends a NIP-98 signed `POST /v1/register` request (routed over Tor by default, or direct HTTPS if you explicitly disabled Tor) containing your x-only Nostr public key, APNs device token, platform, bundle ID, sandbox flag, and a rotating wake tag. The gateway persists a mapping of `Nostr public key → APNs device token` (up to 8 devices per public key) plus platform, bundle ID, sandbox flag, last-updated timestamp, unregistration tombstones, and up to 8,192 recent delivery records, which hold keyed HMAC-SHA256 hashes of `kind 1059` event IDs (retained up to 72 hours so restarts and failovers never re-push old messages) in a SQLite database (`/data/registrations.sqlite`).
- **How notifications are delivered:** The gateway subscribes to public Nostr DM relays for `kind 1059` gift wraps addressed (`#p`) to registered public keys. When an event arrives, the gateway sends a generic APNs alert (`"New private message"`) along with the event ID and opaque already-encrypted `kind 1059` ciphertext (when the whole push payload fits in 4,000 bytes) to Apple APNs. Your device's Notification Service Extension decrypts the payload locally in-place to apply your preview, blocklist, and mute settings. Neither Permissionless Tech nor Apple can read message plaintext or sender identity.
- **Retention and removal:**
  - **30-day inactivity TTL:** Gateway registrations expire automatically after **30 days** without refresh. Active devices refresh automatically every 7 days while Background Notifications remain enabled.
  - **Disabling push or turning on Stealth Mode:** Immediately calls iOS `unregisterForRemoteNotifications()`, wipes local extension state, and sends a signed `POST /v1/unregister` request to remove the `(public key, token)` mapping from the gateway (best-effort if the device is offline).
  - **Replacing identity:** When the Nostr public key changes, sends a best-effort signed `POST /v1/unregister` request for the old public key. If Background Notifications are on, the device then registers its token under the new public key.
  - **Panic wipe:** Synchronously wipes local push state and unregisters from APNs at the OS level. When Tor is on, it also pre-signs a `POST /v1/unregister` request before erasing keychain keys and tries to send it after services reset (waiting up to 75 seconds for a freshly wiped Tor runtime, strictly fail-closed without clearnet fallback, so local wipe never blocks on the network). When Tor is off, it sends no request, so the mapping stays on the gateway until Apple APNs rejects the token or the 30-day inactivity TTL expires.
  - **After an unregister request or an APNs rejection:** Each gateway machine keeps an unregistration tombstone for up to 30 days: a SHA-256 digest of the public key and token, with the time of removal. It stops an older copy on another machine from restoring the mapping. It holds no readable key or token, but someone who already knows both can recognize the digest.
  - **App uninstall or missed offline revocation:** iOS provides no uninstall callback, so a mapping that could not be unregistered immediately remains on the gateway until either Apple APNs rejects a subsequent delivery (`410` / `Unregistered` / `BadDeviceToken`, which triggers immediate server-side deletion) or the **30-day inactivity TTL** expires.

### Universal Invite Links (`bitchat.free`)

Shareable friend and Crew invite links use `https://bitchat.free/invite` and `https://bitchat.free/crew` so messaging apps linkify them and iOS/macOS can open bitchat via Universal Links (`apple-app-site-association`) or fall back to a static landing page (`invite.html`). Newly generated Universal Links place all signed invite parameters (nickname, public keys, binding signature, and Crew metadata/invite token) strictly in the client-only URL fragment (`#`), which browsers and link previewers do not transmit in HTTP requests; the app and fallback page also continue parsing legacy `?` query links for backward compatibility, while in-person friend QR codes use the offline `bitchat://` custom scheme directly and never contact `bitchat.free`. Opening a Universal Link fallback page in a browser or link previewer can still expose standard HTTP request metadata (such as your IP address and the `/invite` or `/crew` path, without the `#` fragment) to the static `bitchat.free` host.

### With Nostr Relays, Internet Gateways, Blossom Servers, and Cashu Mints

Internet-backed features are optional. When enabled or used:

- **Private Nostr envelopes:** bitchat supports both standard **NIP-17 / NIP-44 v2 / NIP-59** encrypted envelopes (for interoperability with standard Nostr clients and linked-device self-copies) and BitChat's legacy `v2:` (XChaCha20-Poly1305) envelopes for backward compatibility with older BitChat clients. Relays can observe the recipient public-key tag (`#p`), event timing and size, and network metadata (if Tor is turned off), but not the message plaintext. The envelope itself does not name its sender. With Tor on, bitchat sends envelopes and receipts over a different Tor circuit than the one that fetches your own messages, so a relay cannot tell from its connections which account sent an envelope. With Tor turned off, both connections come from your IP address, and a relay that holds your inbox can link the envelopes you send to your account. In both cases a relay can compare timing, for example a receipt that follows a delivered message within seconds. In Everyday Mode, bitchat also publishes a public NIP-17 DM relay list (kind 10050), signed by your account key and naming the default relays, so standard clients know where to send. It republishes only when that list changes, and never in Stealth Mode.
- **Public location channels and feeds:** Public location-channel messages, Place Feed posts, threaded replies, emoji reactions (`kind 1`, `kind 7`), notices, and presence include a geohash tag, event kind, timestamp, and a public key. A geohash reveals an approximate area; finer precision reveals a smaller area. Exact GPS coordinates are never included in these public payloads.
- **Public Handle:** If you enable **Public Handle** (off by default), your `kind 0` profile metadata and any global Home Feed posts are published publicly to your configured Nostr relays under your primary Nostr public key.
- **Blossom media attachments:** Optional images on Place Feed posts strip EXIF/GPS metadata locally before uploading to third-party public BUD-02 Blossom media servers (default `blossom.primal.net`, with automatic failover to `nostr.download`, `blossom.ditto.pub`, and `blossom.yakihonne.com`) and include the public URL and SHA-256 hash in the post's `imeta` tag. In remote 1:1 direct messages (photos and voice notes) and private groups (voice notes), media is encrypted locally with a random per-file **AES-256-GCM** key (`EncryptedRemoteMedia`) before uploading opaque ciphertext (`application/octet-stream`) to public BUD-02 Blossom servers that accept opaque blobs (default `nostr.download`, with failover to `blossom.ditto.pub`, `blossom.yakihonne.com`, and `blossom.data.haus`), with the decryption key and SHA-256 digest transmitted only inside the end-to-end encrypted chat envelope. When Tor routing is enabled, uploads and downloads route fail-closed through four distinct Tor stream-isolation contexts (`blossomPublicUpload`, `blossomPublicDownload`, `blossomDMUpload`, and `blossomDMDownload`, isolating public vs. DM media and uploads vs. downloads onto separate circuits); uploads reject HTTP redirects, unauthenticated GET downloads permit up to 3 SSRF-validated HTTPS redirects with credentials stripped, public feed images always require an explicit tap to load, and encrypted chat media requires an explicit tap to load in Stealth Mode, GeoDMs, and unsolicited/unverified chats (auto-loading in Everyday Mode only for your own messages or trusted/verified contacts and groups).
- **Cashu ecash mints:** If you use the optional Cashu wallet, bitchat contacts only the third-party mint URLs you enter or receive in ecash tokens (using blinded signatures under NUT-01/02/03/07/09/12), routed fail-closed through Tor when Tor is enabled. Third-party mint operators have their own logging and retention practices outside Permissionless Tech's control.
- **Read receipts:** Private-message read receipts are on by default in Everyday Mode (and can be turned off in Settings) and are always off in Stealth Mode.
- **Mesh bridge and couriers:** The optional mesh bridge publishes bridge-enabled public mesh messages and presence to a neighborhood rendezvous cell. Those messages are public to participants and relays for that cell. A per-message “nearby only” choice prevents that message from crossing the bridge. Bridge courier drops contain opaque end-to-end encrypted envelopes and a rotating recipient tag. A relay sees which tags a connection asks for. With Tor on, bitchat asks for each day's tags over a separate Tor circuit, keeps your own tag apart from the tags it watches for nearby devices, and publishes drops over a circuit that asks for nothing, so no single connection shows a relay your tags of two days, or a drop you publish next to the tags you watch. With Tor turned off, all of these connections come from your IP address, and a relay can link them. In both cases, the tags your device watches for nearby devices on one day are requested together, and a relay can compare when connections open and change. A device with gateway features enabled may relay signed bridge/location traffic or opaque courier envelopes for nearby mesh devices.

Nostr relays, Blossom servers, and Cashu mints are operated by third parties. Their retention, logging, availability, and privacy practices are outside Permissionless Tech's control. Public events and encrypted events may remain on relays according to each relay's policy.

You can add custom `wss://` relays yourself in settings. Added relays are stored locally, are limited in number, and are erased by panic wipe.

bitchat offers two privacy postures that you can choose during setup or switch anytime in Settings:

- **Everyday Mode** (default on fresh 2.x installs): Routes internet traffic (Nostr relays, Blossom media, Cashu mints, and push gateway registration) over **Tor by default**, stores encrypted private chat history on your device, allows opt-in Background Notifications and Offline Crew Mode, and sends private-message read receipts unless turned off in Settings. You can explicitly disable Tor in Connectivity settings if you prefer lower latency; while Tor is off, every relay, Blossom server, Cashu mint, or push gateway you connect to can see your IP address.
- **Stealth Mode**: Enforces fail-closed Tor routing for all internet traffic, disables Background Notifications, Offline Crew Mode GPS sharing, Ultra Wideband ranging, P2P Wi-Fi bursts, the LoRa bridge, and automatic location-channel presence broadcasts, keeps chat timelines, private group rosters/keys, and queued 1:1 and group deliveries in RAM only, enforces hidden lock-screen previews and the app-switcher privacy cover, suppresses unsolicited nearby-peer lock-screen alerts, unpins any active Lock-Screen Push-to-Talk channel on activation and redacts Lock-Screen Push-to-Talk channel and speaker labels, disables outbound read receipts, requires tap-to-load for remote feed images and encrypted chat media, and arms the triple-tap panic wipe gesture on the header bar.
- **Upgrades from 1.x**: Existing installs preserve their prior Tor setting and RAM-only history until you explicitly choose a mode.

Tor routing can also be toggled independently in Everyday Mode's Connectivity settings at any time.

## Location and Apple Services

Location permission is optional and requested as when-in-use access. It is used to compute geohash channels, bridge rendezvous cells, nearby place labels, and opt-in end-to-end encrypted Offline Crew Mode pins.

- Public mesh chats, geohash channels, Place Feed posts, and mesh bridge announcements never include exact coordinates.
- Exact GPS coordinates are transmitted **only** when you explicitly opt in to Offline Crew Mode location sharing or attach your location to a Crew Check-In inside a private group; those coordinates are end-to-end encrypted to current group members, kept in RAM only, auto-expired after their TTL (default 30 minutes), and hard-disabled in Stealth Mode.
- A selected geohash can still reveal an approximate area to peers and relays.
- When bitchat asks the operating system for a friendly place name, Apple's `CLGeocoder` service may process the location under Apple's privacy terms.
- When Background Notifications are enabled, Apple's Push Notification service (APNs) delivers push wake-ups under Apple's privacy terms.
- Revoking location permission stops live location sampling. Saved bookmarks remain until you remove them, panic-wipe the app, or remove the app.

## Device Hardware, Microphone, Camera, and Media Permissions

- **Bluetooth:** Used to run the peer-to-peer mesh network and, if you opt in, to connect to a nearby Meshtastic or RNode LoRa bridge radio.
- **Nearby Interaction (Ultra Wideband, optional):** Requested only when you opt in to UWB ranging in Everyday Mode; used for indoor centimeter-accurate Crew Radar direction/distance and Point-to-Verify proximity checks with Noise-authenticated peers.
- **Local Network (optional):** Used only for direct peer-to-peer Wi-Fi (`_bitchat-bulk._tcp`) to accelerate Noise-authenticated encrypted photo and file transfers with nearby peers without internet. bitchat does not scan your LAN for unrelated devices or transmit persistent identifiers over Bonjour.
- **Microphone:** Used only while you record a voice note or actively hold live push-to-talk. The resulting audio is sent to the mesh conversation you selected; public-conversation audio is public to that mesh, while private-conversation audio uses the private transport protections described below.
- Voice-note and live-audio files can remain in Application Support under the media retention rules above.
- **Camera and Photo Library:** Camera access is used to scan peer-verification and friend-invite QR codes and when you take a photo to share in a chat (device-linking codes and Crew invites are shared as copy/paste encrypted strings and links rather than camera QR scanning). Photo-library access is used when you choose an image to send or explicitly save a received image to your photo library.
- These permissions can be revoked in system settings. bitchat does not record microphone or camera input while the related capture UI is inactive.

## Cryptography

Private and public features use different protections:

- Mesh private sessions use Noise XX with X25519, ChaCha20-Poly1305, and SHA-256.
- Private group messages (including Offline Crew Mode pins and check-ins) use ChaCha20-Poly1305; group state and relevant mesh packets use Ed25519 signatures.
- Nostr events use secp256k1 Schnorr signatures. Private Nostr envelopes support standard **NIP-17 / NIP-44 v2 / NIP-59** (secp256k1 ECDH, HKDF-SHA256, padded ChaCha20 + HMAC-SHA256) for cross-client interoperability and linked-device self-copies, as well as BitChat's legacy `v2:` format (secp256k1 ECDH, HKDF-SHA256, XChaCha20-Poly1305) for backward compatibility. Neither NIP-17 nor legacy `v2:` provides forward secrecy against later compromise of the recipient's static Nostr private key.
- The persistent private-message outbox and encrypted private chat history use ChaCha20-Poly1305 with device-only keys held in the keychain. Some other protected local identity state uses AES-GCM.
- Public mesh, bridge, geohash, and board content is signed or authenticated as appropriate but is intentionally not confidential.

No cryptographic system can protect content after a recipient reads, copies, screenshots, or exports it.

## Data Retention Summary

- **In-memory public timelines, active connections, Offline Crew Mode pins, and Tri-Band Radio runtime state:** until the app closes, state is cleared, or (for Crew GPS pins) the beacon's TTL expires (default 30 minutes) or (for UWB samples) 10 seconds elapse.
- **Encrypted private chat history and learned 1:1 Nostr peer routes (Everyday Mode, optional):** until cleared, expired by a per-chat disappearing timer (24 hours, 7 days, or RAM-only, for chat history; a timer is applied the next time the app runs, not while it is closed), disabled in Settings, switched to Stealth Mode, panic-wiped, or the app is removed.
- **Push gateway registration (`bitchat-push.fly.dev`, opt-in):** until unregistered (disabling push, Stealth Mode, identity replacement, or panic wipe with Tor on), rejected by Apple APNs (`410`/`Unregistered`), or **30 days of inactivity**, whichever comes first. After an unregister request or an APNs rejection, a tombstone (a digest and the removal time) stays for up to 30 more days.
- **Notification extension handoffs (App Group, opt-in):** ChaCha20-Poly1305 encrypted; retained until opened/consumed, 24 hours, local history disabled, push disabled, Stealth Mode, or panic wipe.
- **Queued outgoing private messages:** until acknowledged, dropped by bounded policy, or 24 hours, whichever comes first (RAM-only for both 1:1 and group outboxes in Stealth Mode or when local history is off, with any saved files removed and their keychain keys scrubbed—or retried once the keychain becomes available; for a conversation set to RAM-only, held in memory only and gone when the app closes).
- **Opaque courier envelopes:** until handed off, evicted by bounded policy, or 24 hours, whichever comes first.
- **Recent public mesh gossip:** up to 6 hours.
- **Public board posts and tombstones:** until expiry, at most seven days.
- **Media:** seven days, or sooner by quota eviction, panic wipe, or app removal. In Stealth Mode, or when local history is turned off, deleted when the app moves to the background (iOS), exits gracefully, or next opens (a file received in the background before the OS terminates a suspended app without callbacks can remain until the next launch).
- **Groups, favorites, preferences, identity keys, linked-device records, Cashu wallet proofs, and bookmarks:** until removed by the feature, panic wipe, or app removal (for private group state and group keys, also removed from disk and scrubbed from the keychain—retrying once the keychain becomes available if locked—when switching to Stealth Mode or turning local history off).
- **Nostr relay, Blossom, and Cashu mint data:** according to the policies of the third-party services that receive it.

## Your Controls

- **Panic wipe:** Trigger Panic Wipe in Settings (or triple-tap the top header bar in Stealth Mode) to synchronously cancel in-flight media work, tear down Tri-Band Radio state (UWB sessions, P2P Wi-Fi transfers, paired LoRa radio and queues), clear local keys, encrypted private history, sessions, preferences, groups, Crew pins, queues, carried mail, public archives, board data, Cashu wallet data, linked-device records, shared notification extension data, and media managed by the app, unregister APNs locally, and, when Tor is on, send a best-effort push gateway revocation.
- **Notification previews:** Hidden by default, so lock-screen alerts do not show message text, sender names, or geohashes. Full previews can be turned on in settings.
- **App-switcher privacy cover (iOS):** On by default. You can turn it off for standard persisted chats in Everyday Mode when private history is enabled; it is always active in Stealth Mode, whenever private history is RAM-only (globally or for an active per-conversation RAM-only chat), and while Crew Radar or Backup & Linked Devices is open. Per-conversation RAM-only chats also hide message previews and search snippets in the Chats inbox.
- **Clearing a conversation:** Clearing the mesh timeline also deletes the recent public gossip this device had stored on disk.
- **Feature controls:** Background Notifications, Offline Crew Mode location sharing, Tri-Band Radio layers (UWB, P2P Wi-Fi bursts, LoRa bridge), Tor routing, mesh bridge, internet gateway, and related internet behaviors can be disabled in the app. Some already-published relay data cannot be recalled.
- **System permissions:** Bluetooth, Nearby Interaction (Ultra Wideband), Local Network, location, microphone, camera, photo-library, and notification permissions can be revoked in system settings.
- **No account:** Permissionless Tech operates no user account database. If you opted in to Background Notifications and want your push registration removed immediately, turn off Background Notifications in Settings (or trigger Panic Wipe with Tor on) while online, or let it expire automatically after 30 days of inactivity.

## What Permissionless Tech Does Not Do

bitchat and Permissionless Tech do not:

- Operate an account database or plaintext messaging backend (the only project-operated endpoints are the optional, opt-in content-blind push gateway and the static Universal Link host `bitchat.free` described above).
- Include advertising, analytics, or tracking SDKs.
- Sell user data or create advertising profiles.
- Include exact GPS coordinates in public mesh, geohash, Place Feed, or unencrypted Nostr payloads.

## Children's Privacy

The project does not knowingly operate a service that collects children's personal data. The app has no account registration or age-verification system. Users and guardians should understand that public mesh, board, bridge, and location-channel posts are visible to other participants and may be relayed.

## Changes to This Policy

Material behavior changes will be reflected in this document and its “Last updated” date. Updating this policy cannot retroactively retrieve data that remained only on a user's device.

## Contact

bitchat is an open source project maintained by Permissionless Tech. For privacy questions:

- View the source: [https://github.com/permissionlesstech/bitchat](https://github.com/permissionlesstech/bitchat)
- Open an issue on GitHub.

---

*This policy is released into the public domain under The Unlicense, like the project itself.*
