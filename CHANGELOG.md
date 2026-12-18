# Changelog

All notable changes to **bitchat** are documented in this file.

## [2.2.3] - 2026-12-18

### Security & Privacy Hardening
- **Before-First-Unlock (BFU) & locked-launch hardening:** Deferred identity, keychain, and Tor initialization safely when iOS protected data is unavailable at launch, eliminating transient identity creation and guaranteeing automatic restoration and queued key-scrub retries after unlock.
- **Stealth Mode & RAM-only guarantees:** Enforced strict RAM-only behavior across private group state, group relay outboxes, learned 1:1 Nostr peer routes, and local moderation lists; blocked unverified/Stealth contact auto-downloads; cleared cached snapshots and Lock-Screen Push-to-Talk channels on Stealth activation; ensured Stealth panic-wipe recovery preserves Stealth/Tor posture.
- **Panic wipe completeness:** Synchronously cancels active Tor/Blossom/push tasks, tears down Tri-Band Radio layers (UWB sessions, P2P Wi-Fi listeners/transfers, LoRa queues), clears local moderation lists, seals/scrubs App Group notification bridge state, and dispatches fail-closed push unregistration after Tor restart.
- **Cryptographic & transport hardening:**
  - Enforced strict authenticated Noise peer binding across BLE directed relays, file transfers, courier drops, UWB ranging, and P2P Wi-Fi bulk offers (deferring auto-accept until TLS/socket readiness and rejecting unauthenticated/blocked peers).
  - Hardened Blossom media SSRF and redirect validation, isolated Tor SOCKS5 circuits across Nostr relays, Blossom media, Cashu mints, relay directories, and push gateway traffic, and tightened NIP-98 / NIP-17 / NIP-44 validation.
  - Added atomic `recordVouchesAndBindSigningKeys` persistence with reentrant exclusive-access synchronization and rollback-safe deferred mutations.
  - Fixed Cashu bearer proof redemption safety, rollback on partial swap failures, and zero-trust mint verification.
  - Hardened `push-gateway` event verification, rate limiting, replay protection, and state durability.

### App Store Compliance & Safety (Guideline 1.2 & Privacy)
- **Local UGC moderation across all public surfaces:** Added **Report & Hide** (with reason selection and optional author block) and **Block Author** across Place Feed, Place Threads, Home Feed, offline Mesh Board Notices, and Public Mesh/Geohash chat via `ContentModerationStore` (100% on-device, RAM-only in Stealth/RAM-only mode, synchronously cleared by Panic Wipe).
- **In-app Privacy Policy, Community Guidelines, and version readout:** Added clickable Privacy Policy link, zero-tolerance Community Guidelines notice, and live `Version 2.2.3 (1)` readout in Onboarding and Settings → About.
- **Photo Library add-only usage description:** Added `NSPhotoLibraryAddUsageDescription` in `bitchat/Info.plist` and all 61 locales in `InfoPlist.xcstrings` for explicitly saving received images to Photos.
- **Notification Service Extension filtering entitlement:** Enabled `com.apple.developer.usernotifications.filtering` for local on-device muting and blocklist suppression without surfacing empty alerts.

### Reliability, Performance & Polish
- **Tor lifecycle & recovery:** Resolved Arti restart/timeout races, drained pending readiness waiters cleanly when restarts defer, and improved per-context circuit rotation on relay failures.
- **BLE mesh & Tri-Band Radio:** Prevented pending-connect preemption bypasses, stabilized inbound batched write pipelines, enforced 10 Hz Crew Radar throttling, and eliminated P2P Wi-Fi accept-before-ready races.
- **Message formatting & localization:** Fixed link detection for HTTPS URLs across modern Apple SDKs; localized all destructive history-clear and device-linking confirmation dialogs; completed 61-locale coverage and sentence-casing audits across 29 locales; aligned Release UI copy with Release build capabilities.
- **Test & CI stabilization:** Fixed deterministic test isolation across SwiftPM, iOS Simulator, `localPackages/Arti` (Swift + Rust), and `push-gateway`.

---

## [2.2.2] - 2026-12-08

- Enabled `com.apple.developer.usernotifications.filtering` on `bitchatNotificationServiceExtension`, hardened BFU/security verification paths and hot-path performance in the client and `push-gateway`, gated BLE pending-connect preemption on discovery admission policy, and refined Quick Join region selection.
