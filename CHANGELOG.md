# Changelog

All notable changes to **bitchat** are documented in this file.

## [2.2.6] - 2026-12-29

### Native iPad Support
- **Full iPadOS compatibility (`#3129`, `#3131`):**
  - Enabled universal iPhone & iPad (`TARGETED_DEVICE_FAMILY = "1,2"`) across `bitchat_iOS`, `bitchatShareExtension`, `bitchatNotificationServiceExtension`, and `bitchatUITests`, with all four iPad orientations (`UISupportedInterfaceOrientations~ipad`) for Split View, Slide Over, and Stage Manager.
  - Updated `ContentSplitLayout` and top-bar chrome so wide iPad canvases (`>= 900pt` — 13" iPad Pro portrait and all iPad landscapes) render balanced two-column layouts (`12pt` gap, `410–460pt` leading pane) with adaptive non-truncating navigation (`ViewThatFits`), while portrait smaller/medium iPads (`744–834pt`), Slide Over, and narrow Split View stay in a spacious single-column layout without affecting iPhone Duo hinge layouts.
  - Enabled hardware keyboard tab shortcuts (`⌘1`–`⌘4`, `⌘,`) on iOS/iPadOS, upgraded photo library selection to `PHPickerViewController` in a native sheet, added iPad trackpad scroll-wheel and indirect-pinch zoom on the 3D globe, added dismissal safeguards on `ShareActivityView`, and made device-linking defaults/icons iPad-aware.

### Security, Privacy & Protocol Hardening
- **Noise, BLE mesh & cryptographic binding:** Counted inbound Noise handshakes per arrival link (`#3022`), kept handshakes waiting on unreadable bytes (`#3021`), required a fresh message before a repeated handshake proves a link (`#2967`), prevented forged packet copies from deduplicating authentic packets (`#3030`), bound prekey bundles (`#3025`) and directed raw files (`#3029`) to Noise-authenticated signing keys, trusted group invite senders over claimed creators (`#2979`), sent group keys only to verified member Nostr keys (`#3016`), and committed to UWB Point-to-Verify nonces before peer replies (`#3033`).
- **Stealth Mode, RAM-only & panic wipe:** Stopped automatic regional geohash subscriptions (`#3122`) and location-channel presence broadcasts (`#3097`) in Stealth Mode; kept RAM-only queued messages out of outbox files (`#3013`); preserved disabled history and read-receipt preferences across panic wipes (`#3024`); cleared BLE sync, media admission, log limiter, and discovery retries on panic wipe (`#3077`); kept panic wipes pending if plain file stores fail to delete (`#2854`); stopped caching every overheard mesh peer in the identity store (`#3017`); cleared local drafts, share handoffs, and push extension state on identity restore (`#2597`); and isolated received media file deletion while rejecting sender-chosen media message IDs (`#3019`).
- **Nostr relay isolation & blocking:** Published gift wraps (`#3046`) and courier tag requests/drops (`#3047`) on isolated relay connections, verified ownership of learned Nostr peer routes (`#2621`), identified location-channel senders by full public key (`#3036`), dropped pre-1970 geohash timestamps safely (`#3020`), and prevented queued DMs or read receipts from being sent to blocked contacts (`#2756`).

### Reliability, Cashu & Release Integrity
- **History, Cashu & bridge resilience:** Rewrote sealed history files when loads drop expired messages (`#3014`), pruned expired messages across aliases before read-receipt scans and cleared active state on macOS sleep (`#2599`), recovered private history saving after key loss (`#2888`), stopped reusing stale DM outbox keys after failed RAM-only scrubs (`#2701`), dropped waiting bridge events when the bridge disables (`#3107`), accepted `2^63` Cashu keyset IDs (`#2714`), and let active `/pay` swaps finish during identity restore (`#2747`).
- **Push gateway & supply chain:** Prevented unsigned requests from exhausting the push gateway's shared rate limit (`#3026`), built the push gateway with the SwiftNIO WebSocket fix (`#2881`), and added Arti Rust-input digest checks on release tags (`#3007`).

---

## [2.2.5] - 2026-12-24

### Reliability & Swift 6 Concurrency Fixes
- **Fixed BLE unlock `0x8BADF00D` watchdog freeze (`#3085`):**
  - Made `BLEMeshEngine.retryPendingIdentityReloadIfNeeded()` short-circuit immediately on a `Mutex<Bool>` latch and dispatch any deferred Keychain reload via `messageQueue.async` instead of blocking the main thread on `messageQueue.sync` during device unlock or app activation.
  - Switched `BLELinkLayer.startMaintenanceTimer()` from `bleQueue.sync` to `bleQueue.async` so foreground service restoration never blocks the main thread behind CoreBluetooth XPC.
  - Mirrored physical BLE link metadata (`BLEPeripheralLinkSnapshot`), subscribed centrals, and the published peripheral characteristic under a leaf `Mutex<BLELinkStateSnapshot>` in `BLELinkStateStore` so `readLinkState`, `snapshotAllLinks`, and `snapshotDirectLinks` never block `mesh.message` or `mesh.sync` behind `bleQueue.sync`.
  - Deferred central-role CoreBluetooth XPC follow-ups (`restartScanning`, `armPendingBackgroundConnectImmediately`, `cancelPeripheralConnection`, discovery admission, and post-restore reconciliation) onto the next `bleQueue.async` turn so `-[CBXpcConnection _handleMsg:]` unwinds before issuing `cancelPeripheralConnection:` / `connect:`.
- **Fixed Swift 6 off-main isolation crashes (`SIGTRAP` / `_dispatch_assert_queue_fail`, `#3072`):**
  - Moved iOS `BGTaskScheduler.shared.register` launch handler registration out of `@MainActor AppDelegate.application(_:didFinishLaunchingWithOptions:)` into a `nonisolated` helper so periodic `BGAppRefreshTask` wakes on BackgroundTasks' background serial queue no longer trip Swift 6 main-actor executor assertions.
  - Moved `AVAudioInputNode.installTap` closure creation and capture-queue `sync` helpers in `PTTCaptureEngine` out of `@MainActor` methods into `nonisolated` helpers so CoreAudio real-time audio render callbacks never assert MainActor isolation during Push-to-Talk capture.
  - Wrapped `NostrPeerRouteStore`, `PrivateConversationModel`, and `ChatViewModel` notification observers in `nonisolated` Combine subscriptions so off-main `NotificationCenter` posts hop safely to `@MainActor`.
- **Places & Tor status polish (`#3074`):** Polished the Tor status pill and removed `?` placeholders in Places rows.
- **Note:** `2.2.4` was held back from the App Store after TestFlight soak testing caught the `BGTaskScheduler` background-refresh crash; `2.2.5` supersedes it as the public release.

---

## [2.2.4] - 2026-12-23

### Security & Privacy Hardening
- **Embedded Tor / Arti hardening & xcframework rebuild:** Added per-run constant-time SOCKS5 authentication (`arti_start_authenticated`), ephemeral loopback port binding (`arti_bound_port()`), 300-second idle stream timeouts, true LRU circuit-isolation eviction, and wired `arti_go_dormant()` / `arti_wake()` for iOS background suspension with synchronous restart readiness clearing (`#2789`, `#2805`).
- **Cryptography & identity protection:** Added RFC 7914 `scrypt` key derivation (v2) for encrypted identity backups, zeroizing `SchnorrPrivateKey` and ephemeral ECDH buffers, `signatureV3` group-state hardening, Crew beacon TTL caps, prekey UKS binding, invite co-signature preservation through web redirects, and Nostr identity binding (`#2795`, `#2811`, `#2838`).
- **Stealth Mode, panic wipe & local storage:** Introduced phase-ordered `PanicWipeRegistry`, unified encrypted disk persistence behind `SealedEnvelopeCodec` and `SealedFileStore`, crypto-shredded Stealth encrypted history keys, encrypted the macOS Blossom media cache with ChaChaPoly, added Share Access Group Keychain bulk-delete fallback, canonicalized iOS media paths, removed the invalid iOS App Group entitlement from macOS, and closed the `UTType(mimeType:)` `.octetStream` MIME allowlist bypass (`#2785`, `#2796`, `#2896`, `#2977`, `#3042`).
- **Universal Links & Cashu wallet safety:** Switched `FriendInvite` and `CrewInvite` Universal Links to `#`-fragment parameters so invite keys/tokens never transit HTTPS query strings; added Stealth Mode transaction-metadata scrubbing, explicit untrusted-mint confirmation UI, fee overflow checks, and fail-closed NUT-12 DLEQ validation (`#2786`, `#2792`).

### Transports, Push Gateway & Reliability
- **Tor-compatible default DM relays & Nostr resilience:** Replaced Tor-blocked (`nos.lol`, `offchain.pub`) and `kind 1059` shadow-dropping (`relay.damus.io`) built-in DM relays with four Tor- and clearnet-verified relays (`relay.primal.net`, `relay.ditto.pub`, `nostr.bitcoiner.social`, `nostr.data.haus`), deferred Nostr inbound verify pipeline allocation until WebSocket connection, deferred BLE courier fallback during Nostr relay wakeup, added forged-signature strike quarantine, retried failed WebSocket writes, and settled unsubscribed EOSE waiters (`#2790`, `#2940`, `#3042`, `#3053`).
- **BLE mesh V3 architecture & reliability:** Completed the compile-time `BLELinkLayer` (`bleQueue`) and `BLEMeshEngine` (`mesh.message`, `handleLinkEvent -> [BLELinkEffect]`) split behind a thin `BLEService` facade; prevented BLE gossip sync self-loopback echoes; added typed Noise `ResetReason` logging; normalized 64-hex Noise peer aliases across BLE handshakes and outbox flushes; replaced nuclear BLE relay queue flushes with admission-time priority shedding; reserved a BLE central slot for fringe peers; and fixed CoreBluetooth restore/scan churn and Noise relay races (`#2692`, `#2787`, `#2896`, `#3042`, `#3059`, `#3061`).
- **Courier mail between versions:** 2.2.4 and newer cannot exchange courier mail sealed to a one-time prekey with 2.2.3 and older, so both devices must update. Courier mail sealed to the static key and live Noise sessions still work between these versions (`#2811`).
- **Crash & concurrency fixes:** Migrated all owned targets to **Swift 6 language mode** with complete strict concurrency, replaced locks with `Synchronization.Mutex`, fixed `TorURLSession` invalidation crashes, eliminated `@unchecked Sendable` data races across services, and moved off-main `Timer` / `CADisplayLink` invalidation safely onto the main thread (`#2791`, `#2798`, `#2998`, `#2999`, `#3000`).
- **Push gateway (`push-gateway/`):** Replaced the blocking POSIX server on Linux with non-blocking SwiftNIO (`NIOHTTP1`), backed `RegistrationStore` with SQLite WAL + HMAC-salted `seenEventIDs`, watched all four new built-in DM relays plus `nos.lol` and `offchain.pub` during rollout, deduplicated concurrent multi-relay verify/rate-limit work, enforced explicit `CLUSTER_SECRET`, and pinned OCI container base images by `@sha256` digest (`#2788`, `#2793`, `#2799`, `#2804`, `#2897`, `#3053`).

### Architecture, Platform Floor, Accessibility & Supply Chain
- **iOS 18 / macOS 15 modernization & release size:** Raised the deployment floor to **iOS 18.0 / macOS 15.0**, migrated all stores and view models to `@Observable` (eliminating view `.shared` singletons and Combine `@Published` bridges), extracted `BitNostrCore` shared package, decomposed service/coordinator/view monoliths, added a Places tab CoreLocation error/retry banner across all 61 locales, converted `BitchatMessage` to a `Sendable` struct with a bounded `@MainActor` render cache, migrated primary views to Dynamic Type with accessibility identifiers, and trimmed Release binary size (`#2794`, `#2800`, `#2801`, `#2806`, `#2943`, `#2948`, `#2949`, `#2951`, `#2954`, `#2955`, `#2975`, `#2994`, `#2995`, `#2996`, `#2997`, `#3042`).
- **Verification & release integrity:** Added the iOS `bitchatUITests` XCUITest suite with deterministic `--ui-testing` isolation, enabled macOS host-bundle tests in CI, reconciled specs/docs with shipped behavior, and published the maintainer OpenPGP release-signing key (`6B9DFE27FC3F03A9F0A53345DA12248D2C1D5C1A`) in `docs/keys/bitchat-release-signing.asc` and `docs/VERIFYING-A-BUILD.md` (`#2793`, `#2797`, `#2803`, `#2897`).

---

## [2.2.3] - 2026-12-20

### Security & Privacy Hardening
- **Before-First-Unlock (BFU) & locked-launch hardening:** Deferred identity, keychain, and Tor initialization safely when iOS protected data is unavailable at launch, eliminating transient identity creation and guaranteeing automatic restoration and queued key-scrub retries after unlock.
- **Stealth Mode & RAM-only guarantees:** Enforced strict RAM-only behavior across private group state, group relay outboxes, and learned 1:1 Nostr peer routes; blocked unverified/Stealth contact auto-downloads; cleared cached snapshots and Lock-Screen Push-to-Talk channels on Stealth activation; ensured Stealth panic-wipe recovery preserves Stealth/Tor posture.
- **Panic wipe completeness:** Synchronously cancels active Tor/Blossom/push tasks, tears down Tri-Band Radio layers (UWB sessions, P2P Wi-Fi listeners/transfers, LoRa queues), seals/scrubs App Group notification bridge state, and dispatches fail-closed push unregistration after Tor restart.
- **Cryptographic & transport hardening:**
  - Enforced strict authenticated Noise peer binding across BLE directed relays, file transfers, courier drops, UWB ranging, and P2P Wi-Fi bulk offers (deferring auto-accept until TLS/socket readiness and rejecting unauthenticated/blocked peers).
  - Hardened Blossom media SSRF and redirect validation, isolated Tor SOCKS5 circuits across Nostr relays, four separate Blossom contexts (`blossomPublicUpload`, `blossomPublicDownload`, `blossomDMUpload`, `blossomDMDownload`), Cashu mints, relay directories, and push gateway traffic, and tightened NIP-98 / NIP-17 / NIP-44 validation.
  - Added atomic `recordVouchesAndBindSigningKeys` persistence with reentrant exclusive-access synchronization and rollback-safe deferred mutations.
  - Fixed Cashu bearer proof redemption safety, rollback on partial swap failures, and zero-trust mint verification.
  - Hardened `push-gateway` event verification, rate limiting, replay protection, and state durability.

### App Store Compliance & Platform Polish
- **In-app Privacy Policy and version readout:** Added clickable Privacy Policy link and live `Version 2.2.3 (1)` readout in Settings → About.
- **Photo Library add-only usage description:** Added `NSPhotoLibraryAddUsageDescription` in `bitchat/Info.plist` and all 61 locales in `InfoPlist.xcstrings` for explicitly saving received images to Photos.
- **Notification Service Extension filtering entitlement:** Enabled `com.apple.developer.usernotifications.filtering` for local on-device muting and blocklist suppression without surfacing empty alerts.

### Reliability, Performance & Polish
- **Tor lifecycle & recovery:** Resolved Arti restart/timeout races, drained pending readiness waiters cleanly when restarts defer, and improved per-context circuit rotation on relay failures.
- **BLE mesh & Tri-Band Radio:** Prevented pending-connect preemption bypasses, stabilized inbound batched write pipelines, enforced 10 Hz Crew Radar throttling, and eliminated P2P Wi-Fi accept-before-ready races.
- **Message formatting & localization:** Fixed link detection for HTTPS URLs across modern Apple SDKs; localized all destructive history-clear and device-linking confirmation dialogs; completed 61-locale coverage and sentence-casing audits across 29 locales; aligned Release UI copy with Release build capabilities.
- **Test & CI stabilization:** Fixed deterministic test isolation across SwiftPM, iOS Simulator, `localPackages/Arti` (Swift + Rust), and `push-gateway`.

---

## [2.2.2] - 2026-12-13

- **Bluetooth Mesh & Delivery:** Fixed duplicate Bluetooth DM retries during delayed handshakes, flushed queued private messages when multi-hop relay routes recover, kept solo BLE scans continuous, and reset nearby alerts across suspension (`#2507`, `#2505`).
- **Security, Privacy & Tor:** Prevented `GroupStore` data loss on read errors and scrubbed unloaded group keys on wipe (`#2514`); kept queued offline group messages and their Keychain key off disk in Stealth and RAM-only modes (`#2470`); stripped OS/build/locale headers from Tor HTTP and WebSocket requests (`#2511`); failed closed on Arti reaper timeout during panic wipe (`#2453`); added stalled-Tor restart backoff (`#2536`); fenced the Notification Service Extension before panic wipe clears notifications and skipped post-wipe sender media cache writes (`#2485`, `#2538`); isolated overlapping NSE completion handlers (`#2396`); declared exempt encryption (`ITSAppUsesNonExemptEncryption = false`).
- **Push, Place Feed & Stability:** Fixed duplicate push notifications and persisted pending push-handoff ACKs across restarts (`#2504`); removed `/drop` and legacy geo Location Notes in favor of Place Feed across all 61 locales (`#2506`); hardened inbound Nostr frame bounds, audio/camera lifecycle, and `push-gateway` relay stability (`#2524`); converted remaining `ChatViewModel` helper back-references to `weak` (`#2547`); hid unsupported Lock-Screen Push-to-Talk UI on builds without PTT capability (`#2380`).

---

## [2.2.1] - 2026-12-10

- **Security, Privacy & Panic Wipe:** Bound outbound Lock-Screen and Dynamic Island Push-to-Talk live voice strictly to the pinned target (`#2422`); separated Nostr DM deduplication, receipts, ACK pacer lanes, and delete tombstones per local identity (`#2388`); switched default public Blossom uploads to per-attempt throwaway auth keys (`#2414`); purged decrypted Blossom media and scrubbed per-group Keychain keys in Stealth/RAM-only modes (`#2456`, `#2361`, `#2363`, `#2326`); prevented removed linked devices from re-linking via NIP-17 self-copies and filtered blocked contacts across rosters and group invites (`#2325`, `#2450`, `#2445`); hardened panic wipe and identity restore isolation (`#2384`, `#2354`, `#2335`, `#2415`, `#2431`, `#2459`, `#2319`).
- **Nostr, Push, BLE Mesh & Cashu:** Published NIP-17 `kind 10050` DM relay lists in Everyday Mode (`#2315`), fixed DM delivery status progression and authenticated App Group push handoffs with 24-hour APNs expiration (`#2448`, `#2359`, `#2444`), restricted BLE RSR to gossip-served types and keyed mesh ping budgets by physical ingress link (`#2440`, `#2441`), hardened Cashu pending-claim quarantine and DLEQ tracking (`#2395`, `#2311`), and canonicalized nicknames and `@mentions` (`#2412`, `#2411`).
- **Stability & Localization:** Fixed PTT warmup, image export, and share-import crashes (`#2458`, `#2429`), isolated voice recording hold ownership (`#2295`, `#2373`), exempted public emoji reactions from spam/rate drops (`#2447`, `#2369`), and memory-mapped `Localizations.zlib` (`#2438`, `#2436`).

---

## [2.2.0] - 2026-12-06

- **Tri-Band Radio Fabric:** Added Band 1 opt-in Ultra Wideband (`NearbyInteraction`) indoor Crew Radar and speed-of-light Point-to-Verify with Noise-bound 6-digit SAS, Band 2 opportunistic AEAD direct P2P Wi-Fi (AWDL / Bonjour) local media bursts with automatic BLE fallback, and Band 3 opt-in BLE-attached LoRa bridge (Meshtastic PhoneAPI & RNode KISS) with rolling airtime admission control (`#2349`, `#2410`), localized across all 61 locales.
- **UX & Chat Polish:** Adopted the iPhone Duo vertical rail (`#2374`), added localized unread dividers and fixed notification scroll landing (`#2352`), replaced Tor geochat timeline notices with a transient connectivity banner (`#2351`), and supported 1-character geohashes (`#2350`).
- **Security, Privacy, Nostr & Push Gateway:** Added Universal Link `#` fragment parsing and switched in-person friend QR codes to offline `bitchat://` links (`#2291`); widened the NIP-59 inbox lookback for back-dated NIP-17 gift wraps (`#2301`); woke Tor inside background push fetch (`#2294`); gated remote voice upgrades on trust/Stealth policy (`#2290`); improved Cashu mint selection/backoff (`#2312`, `#2324`) and hardened `push-gateway` with hashed tombstones and internal port isolation (`#2289`, `#2317`, `#2278`, `#2293`).

---

## [2.1.3] - 2026-12-04

- **Security, Privacy & Panic Wipe:** Restored the iOS app-switcher privacy cover default to on in Everyday Mode with per-conversation RAM-only coverage and snapshot cleanup retry (`#2219`, `#2214`, `#2215`); redacted Lock-Screen PTT labels and suppressed nearby-peer alerts in Stealth Mode (`#2104`, `#2103`, `#2188`); aborted voice capture synchronously on panic wipe and serialized `TorManager` lifecycle transitions with a temporary Tor lease for post-panic push unregistration (`#2221`, `#2196`, `#2185`, `#2197`); hardened Cashu V3/V4 validation and encrypted remote media checks (`#2218`, `#2267`, `#2283`, `#2223`).
- **Tor, Mesh & Nostr Reliability:** Rebuilt `arti.xcframework` with SOCKS5 task cancellation and per-run runtime reaping (`#2163`, `#2187`, `#2222`); fixed stalled Nostr DM relay recovery (`#2260`, `#2217`) and BLE/Nostr DM and group handoffs (`#2183`, `#2269`, `#2270`).
- **61-Locale Localization & Stability:** Expanded app localization to 61 locales with localized `InfoPlist.xcstrings` (`#2184`, `#2282`) and fixed `NotificationDelegate` main-thread and remote-media crashes (`#2182`, `#2287`).

---

## [2.1.2] - 2026-12-02

- **Security, Concurrency & Crypto:** Shipped multi-context Tor stream isolation, Stealth Mode/Crew Radar/device-linking hardening (`#2164`), full Swift 6 strict concurrency (`SWIFT_STRICT_CONCURRENCY = complete`), crypto zeroization, sealed NSE metadata, macOS adaptive split layout, and 30-locale NSE localization (`#2108`, `#2095`); removed fail-open relay and read-receipt defaults (`#2091`).
- **Transport & Stability:** Preferred reachable BLE mesh links before Nostr failover (`#2157`), fixed group message status for unreachable/removed members (`#2156`), fixed Blossom HTTP 415 encrypted media uploads (`#2149`), weak-linked `PushToTalk` to fix macOS launch crashes (`#2094`), and added shared cross-platform wire-format golden vectors (`#2089`).

---

## [2.1.1] - 2026-11-30

- **Features & UX:** Added iPhone Duo adaptive layout, Live Mesh Cockpit, Places Town Square, and Flex Tabletop mode (`#1997`); completed 30-locale translations (`#1996`); ported the public mesh/geohash spam filter (`#1817`); unified the contact profile sheet (`#2035`) and scoped fullscreen media lightbox (`#2057`).
- **Networking & Security:** Fixed BLE-to-Nostr DM continuity and route exchange (`#2072`); hardened crypto, Tor/Arti (`.onion` + SOCKS5), Blossom redirects, push gateway verification, and `libsecp256k1` provenance checks (`#2070`, `#2022`, `#2016`); fixed Nostr keepalive ping continuation crashes (`#2042`) and preserved 1.x signing compatibility (`#2020`).

---

## [2.1.0] - 2026-11-29

- **Zero-Knowledge Background Push, Crew Mode, NIP-17 & Cashu:** Added opt-in zero-knowledge APNs Background Notifications (`bitchat-push.fly.dev` multi-region gateway with 30-day TTL and on-device `bitchatNotificationServiceExtension` decryption), Offline Crew Mode (RAM-only encrypted GPS pins, check-ins, and Crew invites), standard NIP-17 / NIP-44 v2 / NIP-59 interoperability, optional Cashu ecash wallet over Tor, portable `IdentityRecoveryKit` backups, and `DeviceLinkingService` pairing (`#1985`, `#1991`, `#1995`).
- **Encrypted Remote Media, Universal Links & Performance:** Added per-file AES-256-GCM Blossom remote media encryption and `bitchat.free` Universal Links (`#1993`), hardened Keychain cleanup and push handoffs (`#1994`), and shipped app-wide BLE, crypto, storage, and UI performance improvements (`#1971`, `#1987`).

---

## [2.0.0] - 2026-11-28

- **Everyday Mode, Stealth Mode & Encrypted History:** Introduced Everyday Mode with ChaCha20-Poly1305 encrypted local history (`private-chats.sealed`) alongside RAM-only Stealth Mode, defaulted Tor **ON** everywhere on fresh 2.x installs while preserving 1.x upgrade postures, and rebuilt navigation with unified Liquid Glass chrome, inbox tabs, in-chat search, quoted replies, and emoji reactions (`#1925`, `#1964`).
- **Private Groups, Feeds, 3D Globe & Lock-Screen PTT:** Added encrypted hybrid mesh/Nostr private groups (`GroupProtocol`), unified Contacts with signed mesh-to-Nostr bindings (`#1967`, `#1936`), spatial Place Feed, Home Feed, BLE Gateway feed bridge, local Web-of-Trust, Tor Blossom media, and 3D Globe beacons (`#1934`), plus Lock-Screen Push-to-Talk (`PTChannelManager`), `@Observable` architecture migration, and hardened notification routing and suppression (`#1969`, `#1970`).
