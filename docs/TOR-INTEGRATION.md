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
- Blossom media fetches (still tap-to-load), Cashu mint requests, push webhook registration, and the geo-relay directory fetch also go direct.

The settings UI states this while the toggle is off.

`GeoRelayDirectory` keys its Tor wait on the *preference*, not on live readiness, and this distinction is load-bearing. With Tor off, waiting for a client that has been shut down would spend the full bootstrap timeout on every refresh and freeze the directory on its cached copy. With Tor on but not ready, the wait must still fail so the fetch is skipped rather than silently leaking the IP.

## Relays

Private messages target the built-in relay set plus any relays added by hand (`NostrRelaySettings`, capped at 8). The built-in set is four well-known clearnet hostnames, so adding custom `wss://` or `.onion` relays lets users work around filters blocking those hosts. Cleartext `ws://` is rejected on clearnet hosts and only permitted for `.onion` addresses; `arti-client` is built with `onion-service-client` (`allow_onion_addrs(true)`) so v3 `.onion` relays route natively over Tor. When every one of these DM relays fails over Tor, `NostrRelayManager` gives the `.nostrDM` context a fresh circuit (`TorURLSession.rotateSession(for:)`) and tries again. After two such failed rounds while the app is in the foreground and Tor still reports ready, it restarts Arti, on the theory that its guard connections went dead without Tor noticing. A second restart can follow 120 seconds after the first, and each later gap is twice the one before, up to 30 minutes, until a DM relay connects. This keeps a relay-side block, which a restart cannot fix, from restarting Arti every two minutes.

## Restart notifications and session rebuilds

`TorManager` posts three notifications that other components act on: `.TorWillStart`, `.TorWillRestart`, and `.TorDidBecomeReady`. `NostrRelayManager` depends on the order of the restart pair:

- **`.TorWillRestart` is posted on the main actor, in one synchronous step with the teardown.** `restartArti()` first clears `isReady`, then rebuilds `TorURLSession`, then posts. A subscriber that runs synchronously therefore sees Tor as not ready and runs before any cancellation callback of the old sessions reaches the main actor.
- **`NostrRelayManager` handles it synchronously.** It disconnects every relay socket, clears relay backoff, keeps EOSE callbacks that were parked for Tor and restarts their fallback timers, and, when activation is allowed and the app is in the foreground, parks its relay keys. It does not dial: a socket opened now would go to the Arti instance that is about to stop. A change that posts `.TorWillRestart` off the main actor, or after a suspension, brings back false reconnect penalties for sockets that the rebuild cancelled.
- **Reconnect is driven by `.TorDidBecomeReady`.** The notification is posted after the ready waiters are resumed and is delivered to `NostrRelayManager` asynchronously on the main queue. The handler does nothing if Tor is no longer ready by then. Parked relay keys have no timeout of their own; a restart that never completes shows as `.TorBootstrapDidStall`, and parked EOSE callbacks fire through their fallback timers.

`TorURLSession.rebuild()` invalidates and cancels every cached session and rotates the SOCKS isolation nonce. It is safe to call more than once, and several owners call it:

- `TorManager`: `restartArti()` before it posts `.TorWillRestart`, `shutdownCompletely()`, and `wipeStateDirectoryForPanic()`.
- `NetworkActivationService.stopForPanic()`: explicitly, right before it calls `shutdownCompletely()`, which rebuilds again.
- `TorURLSession.setProxyMode(useTor:)`: when the mode changes.
- `AppRuntime`: on iOS foreground recovery and macOS system wake, before it waits for Tor, or before it reconnects directly when Tor is off. This is the only rebuild when no restart follows.

Foreground recovery must not rebuild after Tor is ready: requests that start at that point would be cancelled. The background push wake is the exception. When Tor was not ready at the start of the wake, it rebuilds after its own wait and resets the relay connections right after.

## Artifact maintenance

- Binary provenance, rebuild steps, and current hashes: `docs/ARTI-BINARY-PROVENANCE.md`, enforced by `.github/workflows/arti-provenance.yml`.
- The xcframework must include iOS device, iOS simulator, and macOS arm64 slices.
- Any refresh reviews the Rust source, `Cargo.lock`, generated header, build script, and new hashes together. A binary-only update is not acceptable.

## Known gaps in Arti (`localPackages/Arti/arti-bitchat`)

1. **No bridges or pluggable transports:** `arti-client` is built with `default-features = false` and features `["tokio", "rustls", "onion-service-client"]` — no `pt-client`, no `bridge-client` — and `arti-bitchat/src/lib.rs` bootstraps from stock configuration with no bridge lines and no configurable directory authorities. In a network that blocks public Tor relays/authorities, bootstrap stalls at 75s (reported cleanly to the user while BLE mesh continues working), and obfs4/snowflake/meek are not yet available.
2. **Swift-side per-context stream isolation:** `arti-bitchat/src/socks.rs` supports RFC 1929 username/password credentials mapped to Arti `StreamPrefs::set_isolation(...)` tokens (with handshake timeouts, typed `TorAddr` validation, and full-duplex `copy_bidirectional`), and `lib.rs` supports `DormantMode::Soft`/`Normal` and interruptible bootstrap; wiring distinct RFC 1929 isolation credentials per Swift transport context (DM / geohash / Blossom / directory) on iOS/macOS `URLSession` remains a follow-up.

## Dev bypass (local only)

Define the Swift compiler flag `BITCHAT_DEV_ALLOW_CLEARNET` to allow direct network access without Tor while developing. Never enable it in release builds.
