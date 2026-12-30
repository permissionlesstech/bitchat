# Tor integration

## Overview

Tor routing **defaults ON everywhere** — in both **Everyday Mode** and **Stealth Mode** (disabling it is an explicit opt-out in Settings → Connectivity; Stealth Mode locks Tor ON). When Tor routing is enabled, all app-managed internet traffic is routed fail-closed through Tor: when Tor is wanted but not ready, requests queue or abort rather than falling back to clearnet.

Tor is provided by **Arti, in-process**, vendored as a Swift package under `localPackages/Arti` wrapping a Rust static-library xcframework. There is no `tor` binary, no `torrc`, and no control port. A SOCKS5 listener on `127.0.0.1:39050` is the only interface.

## Key pieces

- **`TorManager`** — owns the Arti client and its data directory under Application Support, exposes the SOCKS port (`TorProxyDefaults`), tracks foreground/dormant state, and provides `awaitReady()` (default timeout `TorManager.defaultBootstrapTimeout` = 75s).
  - `torEnforced` is compile-time: true unless `BITCHAT_DEV_ALLOW_CLEARNET` is defined. It is not set anywhere in `Configs/` or the project file, so release builds enforce.
  - `isStarting` and `bootstrapProgress` describe an attempt in flight.
  - `bootstrapDidStall` becomes true when an attempt spends its whole 75-second deadline without completing, and posts `.TorBootstrapDidStall`. This is the state a network that blocks Tor produces, and it is deliberately distinct from `isStarting`: without it the UI says "starting tor…" indefinitely. It is cleared on each new start or restart.
  - Interface transitions (e.g. Wi-Fi ↔ Cellular) and macOS system wake trigger `handleNetworkPathChange(interfaceChanged:)` / `restartArti()` via `NetworkActivationService` and `AppRuntime` so stalled circuits recover cleanly without duplicate `NWPathMonitor` instances.
- **`TorURLSession`** — lazily creates an ephemeral `URLSession` with the SOCKS5 proxy configured when Tor is on, and an unproxied ephemeral session only if Tor is explicitly turned off. `setProxyMode(useTor:)` is driven by `NetworkActivationService`.
- **`NetworkActivationService`** — decides whether Tor and Nostr networking may run at all. Tor starts when the activation policy permits it *and* the Tor preference is on. `persistedTorPreference(in:)` is a `nonisolated` read of that preference for callers off the main actor.

## Lifecycle and panic wipe

`TorManager` runs start, restart, and shutdown as detached tasks. The panic wipe (`wipeStateDirectoryForPanic()`) is a synchronous call on the main actor. Three mechanisms in `localPackages/Arti/Sources/TorManager.swift` keep them apart:

- **One lifecycle operation at a time.** `ArtiLifecycleExecutor` runs `start` and `stop` one after another. It holds its own FIFO lock because both suspend while they poll Arti, and an actor alone would let one run in the middle of the other.
- **Generation fence.** Every start, restart, shutdown, move to dormancy, and panic wipe bumps a generation in `ArtiLifecycleFence`. Detached work keeps the generation it was started for and stops when the generation has moved on.
- **Transaction lock.** `ArtiLifecycleFence.transactionLock` makes the following mutually exclusive:
  - the start transaction: generation check, a pending cleanup, creation of the data directory, `arti_start`;
  - the panic transaction: panic epoch bump, `arti_stop`, bounded wait, deletion of the data directory;
  - every other deletion of the data directory or its `cache/` folder: `retryBootstrap(clearState:)`, corrupt-state recovery, a start that a panic wipe superseded, and the deferred wipe after a shutdown.

Rules that follow from this, and that a change to the lifecycle must keep:

- **Lock order** is `transactionLock`, then the fence's state lock. Code that holds `transactionLock` must not hop to the main actor: the panic wipe waits for that lock on the main thread.
- **Who may create or delete `Application Support/bitchat/arti`.** Only code that holds `transactionLock`, on the main actor too. The one exception is the Rust run: it also creates the directory, asynchronously after `arti_start` returns. `arti_stop` waits for that run to unwind before the panic wipe deletes. If the run does not end in time, the panic wipe deletes the directory anyway and sets a deferred wipe (`shutdownRemediation`), which deletes it again later.
- **The return value of `wipeStateDirectoryForPanic()` gates the panic transaction.** It is true only when Arti stopped within the wait, and the data directory and the legacy C-Tor directories are absent or were deleted. `ChatViewModel+PanicWipe` commits the panic only when it is true; otherwise the recovery markers stay and transports remain stopped until the wipe is retried at the next launch. A deletion that runs outside `transactionLock` can overlap the panic deletion, fail with "No such file", and turn a completed wipe into a reported failure.
- **How long the panic wipe can block the main thread.** It waits for a start transaction in flight, then for `arti_stop` (up to 2 s for the run to unwind and up to 0.5 s for its runtime to shut down), then polls `arti_is_running()` for up to 2 s. A lifecycle task that waits for `transactionLock` meanwhile blocks its thread for the same time.
- **A stop that has not finished.** `arti_is_running()` stays non-zero while the runtime of a stopped run is still shutting down. After its own stop (restart, shutdown or panic wipe), `TorManager` waits for that to end before the next `arti_start` and does not treat it as a client that is already running (`awaitingFreshStartAfterStop`).

## Complete outbound network inventory

Every app-initiated HTTP/WebSocket call site routes through `TorURLSession`:

1. **`NostrRelayManager`** — Nostr relay WebSockets (private messages, geochat, Place Feed, Home Feed, presence heartbeats, profile metadata, NIP-65 relay lists), with periodic WebSocket keepalive pings to detect dead Tor circuits.
2. **`GeoRelayDirectory`** — geohash relay directory CSV refresh (only forces refresh after retry backoff, avoiding routine restart beacons).
3. **`BlossomMediaService`** — Blossom media uploads and downloads (with tap-to-load in `BlossomMediaAttachmentView` to prevent zero-click media fetches).
4. **`CashuMintClient`** — Cashu ecash mint API requests.
5. **`PushWakeupService`** — silent push relay webhook registration (disabled in Stealth Mode; panic-wipe unregister uses an ephemeral session only when Tor was already off).

Non-`URLSession` OS-level network surfaces:
- **Apple Maps reverse geocoding (`CLGeocoder` in `LocationStateManager`)** — resolves human-readable place names for GPS/bookmarked geohashes. **Suppressed in Stealth Mode** so coordinates never leave the device via Apple clearnet services.
- **Apple Push Notification service (APNs)** — OS-managed push wakeup delivery when opted in; disabled in Stealth Mode.

## The Tor preference is user-visible

There is a **Tor Routing** toggle in Settings, persisted under `networkActivationService.userTorEnabled`, coordinated with Privacy Mode (`Everyday` vs `Stealth`):

- Fresh installs default to **Everyday Mode** with **Tor ON** (`userTorEnabled` unset → defaults `true`, fail-closed). No outbound network calls run until the user grants location permission, adds a mutual friend, or opens a location channel.
- **Stealth Mode** enforces Tor ON (`userTorEnabled = true`, fail-closed), disables disk history persistence, disables read receipts and push wakeups, suppresses clearnet `CLGeocoder`, and arms triple-tap panic wipe.
- Upgrades from 1.x run `PrivacyModeSettings.migrateLegacyInstallIfNeeded()` before startup networking, pinning `.stealth` + RAM-only history for 1.x users who relied on 1.x's defaults (or preserving explicit `userTorEnabled = false`).

Turning Tor off is a real change in exposure, not a performance tweak. Every fail-closed guard is conditioned on the preference, so with it off:

- relay WebSockets connect directly, and every relay operator sees the device IP — including relays carrying private messages;
- a relay that holds the account's inbox subscription sees the outgoing gift wraps and acks arrive from the same IP address, so it can link each one to the account that sent it. With Tor on they leave on a circuit of their own (`giftWrapSend`, and `ownKeyGiftWrapSend` for linked-device copies), apart from the `.nostrDM` circuit that names the account key;
- Blossom media fetches (still tap-to-load), Cashu mint requests, push webhook registration, and the geo-relay directory fetch also go direct.

The settings UI states this while the toggle is off.

Some separations exist only as separate Tor circuits, so they are lost with Tor off, when every socket comes from one IP address. Courier drop tags are one of them. With Tor on, each UTC day's tags are requested on a circuit of their own, the device's own tag apart from the tags of the peers it watches for, and drops are published on a circuit that asks for nothing (`BridgeCourierService.DropWatch`). With Tor off, a relay can link a device's tags across days and link its drops to the tags it watches.

`GeoRelayDirectory` keys its Tor wait on the *preference*, not on live readiness, and this distinction is load-bearing. With Tor off, waiting for a client that has been shut down would spend the full bootstrap timeout on every refresh and freeze the directory on its cached copy. With Tor on but not ready, the wait must still fail so the fetch is skipped rather than silently leaking the IP.

## Relays

Private messages target the built-in relay set plus any relays added by hand (`NostrRelaySettings`, capped at 8). The built-in set is four well-known clearnet hostnames, so adding custom `wss://` or `.onion` relays lets users work around filters blocking those hosts. Cleartext `ws://` is rejected on clearnet hosts and only permitted for `.onion` addresses; `arti-client` is built with `onion-service-client` (`allow_onion_addrs(true)`) so v3 `.onion` relays route natively over Tor. When every one of these DM relays fails over Tor, `NostrRelayManager` gives the `.nostrDM` context a fresh circuit (`TorURLSession.rotateSession(for:)`) and tries again. After two such failed rounds while the app is in the foreground and Tor still reports ready, it restarts Arti, on the theory that its guard connections went dead without Tor noticing. A second restart can follow 120 seconds after the first, and each later gap is twice the one before, up to 30 minutes, until a DM relay connects. This keeps a relay-side block, which a restart cannot fix, from restarting Arti every two minutes.

## Artifact maintenance

- Binary provenance, rebuild steps, and current hashes: `docs/ARTI-BINARY-PROVENANCE.md`, enforced by `.github/workflows/arti-provenance.yml`.
- The xcframework must include iOS device, iOS simulator, and macOS arm64 slices.
- Any refresh reviews the Rust source, `Cargo.lock`, generated header, build script, and new hashes together. A binary-only update is not acceptable.

## Known gaps in Arti (`localPackages/Arti/arti-bitchat`)

1. **No bridges or pluggable transports:** `arti-client` is built with `default-features = false` and features `["tokio", "rustls", "onion-service-client"]` — no `pt-client`, no `bridge-client` — and `arti-bitchat/src/lib.rs` bootstraps from stock configuration with no bridge lines and no configurable directory authorities. In a network that blocks public Tor relays/authorities, bootstrap stalls at 75s (reported cleanly to the user while BLE mesh continues working), and obfs4/snowflake/meek are not yet available.
2. **Swift-side per-context stream isolation:** `arti-bitchat/src/socks.rs` supports RFC 1929 username/password credentials mapped to Arti `StreamPrefs::set_isolation(...)` tokens (with handshake timeouts, typed `TorAddr` validation, and full-duplex `copy_bidirectional`), and `lib.rs` supports `DormantMode::Soft`/`Normal` and interruptible bootstrap; wiring distinct RFC 1929 isolation credentials per Swift transport context (DM / geohash / Blossom / directory) on iOS/macOS `URLSession` remains a follow-up.

## Dev bypass (local only)

Define the Swift compiler flag `BITCHAT_DEV_ALLOW_CLEARNET` to allow direct network access without Tor while developing. Never enable it in release builds.
