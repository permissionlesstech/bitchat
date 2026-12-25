# App Store Review Notes — bitchat 2.2.4

This document provides Apple App Review with concise technical context for capabilities, permissions, privacy controls, and decentralized features in **bitchat 2.2.4**.

---

## 1. Account-Free Usage & Testing Without Credentials

- **No sign-in or demo account is required.** bitchat is 100% account-free and generates cryptographic keys locally on first launch.
- Tap **Get Started** on onboarding, choose **Everyday Mode** (default) or **Stealth Mode**, and enter any display nickname to test all features immediately.
- Nearby peer-to-peer Bluetooth mesh messaging can be tested between two physical devices with Bluetooth enabled. Public internet location channels (**Places** tab) work on a single device over Nostr relays (routed through bundled Tor/Arti by default).

---

## 2. Decentralized Content Controls

bitchat is a decentralized peer-to-peer mesh and Nostr client with no central content server operated by Permissionless Tech:

- **Blocking:** Users can block any mesh peer or Nostr author directly from chat messages, Place Feed, Place Threads, Home Feed, or via `/block`. Blocked peers and Nostr pubkeys are filtered locally across views and suppressed on-device in notifications.
- **Privacy Policy:** Permanently accessible under **Settings → About** (`AppInfoAboutPane`) with a direct link to `https://github.com/permissionlesstech/bitchat/blob/main/PRIVACY_POLICY.md`.

---

## 3. Background Modes (`UIBackgroundModes`)

- **`bluetooth-central` & `bluetooth-peripheral`:** Maintains Bluetooth LE mesh discovery and encrypted message relay while backgrounded.
- **`push-to-talk`:** Powers iOS `PTChannelManager` Lock-Screen Push-to-Talk voice channels (`com.apple.developer.push-to-talk`).
- **`audio`:** Used solely for active Push-to-Talk voice transmission/playback and active voice-note playback while the screen locks or the app transitions to background. Audio sessions are deactivated promptly when playback or Push-to-Talk ends; bitchat does not play silent background audio to stay alive.
- **`fetch` (`chat.bitchat.refresh`):** Periodic background refresh for pending encrypted message deliveries and maintenance.
- **`remote-notification`:** Delivers opt-in content-blind APNs wake-ups (Everyday Mode only, off by default) decrypted locally inside `bitchatNotificationServiceExtension`.

---

## 4. Entitlements & Special Capabilities

- **`com.apple.developer.usernotifications.filtering` (Notification Service Extension):** Used strictly to suppress notifications locally on-device after decrypting an incoming `kind 1059` Nostr gift wrap when the sender is blocked, the conversation is muted, or the event was already delivered—preventing unwanted or blank alerts without exposing sender metadata to the push gateway.
- **`com.apple.developer.push-to-talk` & `com.apple.developer.usernotifications.time-sensitive`:** Used for opt-in Push-to-Talk channels and user-initiated Offline Crew Mode SOS / urgent check-in alerts.
- **macOS `com.apple.security.network.server`:** Used solely for:
  1. The bundled in-process Tor/Arti local loopback SOCKS5 proxy (`127.0.0.1` only), and
  2. Direct peer-to-peer local Wi-Fi bulk file transfers (`_bitchat-bulk._tcp` over AWDL/Bonjour) between Noise-authenticated nearby peers.

---

## 5. App Transport Security (`.onion` Exception)

- `NSAppTransportSecurity` enforces HTTPS everywhere on the clearnet and contains a single narrow `NSExceptionDomains` entry for `.onion` (`NSIncludesSubdomains = true`, `NSExceptionAllowsInsecureHTTPLoads = true`).
- Tor v3 `.onion` hidden services authenticate the server's Ed25519 public key and encrypt traffic end-to-end at the Tor onion-routing layer inside the bundled Arti runtime; `ws://*.onion` Nostr relays are only reachable through Tor when Tor routing is enabled.

---

## 6. Optional Cashu Ecash Wallet (Guideline 3.1.5(b))

- bitchat includes an optional, non-custodial peer-to-peer **Cashu** ecash wallet that allows users to send and receive bearer ecash tokens directly between peers (including offline over Bluetooth mesh) using user-selected third-party Cashu mints.
- Cashu tokens are **not** used to purchase digital goods, subscriptions, or unlock any app features—all app functionality is 100% free and open source.
- Optional token links sent to non-bitchat recipients reference `redeem.cashu.me` solely as an external open-protocol token redemption helper, not a payment flow for in-app features.

---

## 7. Encryption & Export Compliance

- `ITSAppUsesNonExemptEncryption` is set to `false`. bitchat is publicly available open-source software (public domain / Unlicense, source published at `https://github.com/permissionlesstech/bitchat`), qualifying under standard public-domain / open-source encryption exemptions (EAR §742.15(b) / Apple export compliance).

---

## 8. Privacy Manifests & App Store Nutrition Labels

- Bundled `PrivacyInfo.xcprivacy` manifests are included in all four executable targets (`bitchat`, `bitchatClip`, `bitchatShareExtension`, `bitchatNotificationServiceExtension`).
- No analytics, advertising, or tracking SDKs exist in the app (`NSPrivacyTracking = false`).
- The main app manifest declares `NSPrivacyCollectedDataTypeDeviceID` (APNs token) and `NSPrivacyCollectedDataTypeUserID` (Nostr public key) under *App Functionality*, *Data Not Linked to You*, reflecting the strictly opt-in content-blind push gateway (`https://bitchat-push.fly.dev`).
- `bitchatClip` declares zero collected data types (`NSPrivacyCollectedDataTypes = []`) and only UserDefaults reasons `CA92.1` and `1C8F.1` (for the shared App Group handoff).

---

## 9. App Clip (`chat.bitchat.Clip`)

- **Purpose:** Instant, account-free foreground Bluetooth LE mesh onboarding (`https://bitchat.free/nearby`, optional `?p=<16-hex-peer-id>`). Users pick a display nickname, join the nearby Bluetooth mesh chat, exchange end-to-end encrypted Noise XX 1:1 DMs with nearby peers, and optionally upgrade via `SKOverlay` (`Get App`).
- **No background modes or network calls:** `bitchatClip` operates strictly over foreground CoreBluetooth (`CBCentralManager` / `CBPeripheralManager` with no state restoration identifiers and no `UIBackgroundModes`). It never bundles Tor, Nostr relays, push notifications, or Cashu.
- **Seamless upgrade handoff:** The Clip stages a ChaCha20-Poly1305-sealed snapshot (identity keys, nickname, verified peers, and recent BLE messages) in the shared App Group (`group.chat.bitchat`) under a Keychain sealing key. On first full-app launch, `chat.bitchat` imports the session once (without overwriting any existing full-app identity) and immediately deletes the staged envelope and sealing key.
- **Testing:** Invoke via `https://bitchat.free/nearby` (or `bitchat://nearby`) using a Local Experience or App Store Connect App Clip Experience on two physical devices with Bluetooth enabled. No login or credentials are required.
