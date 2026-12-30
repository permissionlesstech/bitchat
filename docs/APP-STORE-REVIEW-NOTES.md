# App Store Review Notes — bitchat 2.2.6

Technical context for capabilities, permissions, and privacy controls in **bitchat 2.2.6** (iOS 18+ / iPadOS 18+ / macOS 15+).

## 1. Account-Free Usage & Testing Without Credentials
- **No sign-in or demo account required.** Keys are generated locally on first launch.
- Tap **Get Started**, pick **Everyday Mode** (default) or **Stealth Mode**, and enter any nickname to test immediately.
- Test BLE mesh messaging between two physical devices with Bluetooth on, or test **Places** channels on one device over Nostr relays (routed through bundled Tor/Arti by default).
- On **iPad**, the app natively supports all four orientations, Split View, Slide Over, Stage Manager, two-column adaptive layouts, and hardware keyboard navigation (`⌘1`–`⌘4`, `⌘,`).

## 2. Decentralized Content Controls
- bitchat is a decentralized peer-to-peer mesh and Nostr client with no central content server operated by Permissionless Tech.
- **Blocking:** Users can block any mesh peer or Nostr author from chat messages, Place Feed, Place Threads, Home Feed, or via `/block`. Blocked peers/pubkeys are filtered locally across all views and suppressed on-device in notifications.
- **Privacy Policy:** Always accessible under **Settings → About** (`https://github.com/permissionlesstech/bitchat/blob/main/PRIVACY_POLICY.md`).

## 3. Background Modes (`UIBackgroundModes`)
- **`bluetooth-central` & `bluetooth-peripheral`:** Maintains BLE mesh discovery and encrypted message relay in background.
- **`push-to-talk`:** Powers iOS `PTChannelManager` Lock-Screen Push-to-Talk channels (`com.apple.developer.push-to-talk`).
- **`audio`:** Used only for active Push-to-Talk voice transmission/playback and active voice-note playback while locked/backgrounded; audio sessions deactivate promptly when finished (never plays silent background audio).
- **`fetch` (`chat.bitchat.refresh`):** Periodic background refresh for pending encrypted message deliveries and mesh maintenance.
- **`remote-notification`:** Delivers opt-in content-blind APNs wake-ups (Everyday Mode only, off by default) decrypted locally inside `bitchatNotificationServiceExtension`.

## 4. Entitlements & Special Capabilities
- **`com.apple.developer.usernotifications.filtering`:** Used only in `bitchatNotificationServiceExtension` to suppress a push on-device when the sender is blocked or muted, or the push is a duplicate, over 24 hours old, a receipt or control message, or cannot be decrypted (such as after push is turned off).
- **`com.apple.developer.push-to-talk` & `com.apple.developer.usernotifications.time-sensitive`:** Used for opt-in Push-to-Talk channels, live messages from favorites, and user-initiated Offline Crew Mode SOS / urgent check-in alerts. Never time-sensitive in Stealth Mode.
- **macOS `com.apple.security.network.server`:** Used solely for the bundled in-process Tor/Arti loopback SOCKS5 proxy (`127.0.0.1`) and direct Noise-authenticated local Wi-Fi bulk file transfers (`_bitchat-bulk._tcp`).

## 5. App Transport Security (`.onion` Exception)
- `NSAppTransportSecurity` enforces HTTPS on clearnet with one narrow `.onion` exception (`NSIncludesSubdomains = true`, `NSExceptionAllowsInsecureHTTPLoads = true`). Tor v3 `.onion` services authenticate the server's Ed25519 key and encrypt end-to-end inside bundled Arti.

## 6. Optional Cashu Ecash Wallet (Guideline 3.1.5(b))
- Non-custodial peer-to-peer Cashu ecash wallet using user-selected third-party mints. Tokens never purchase digital goods, subscriptions, or app features (100% free and open source). Optional `redeem.cashu.me` links for non-bitchat recipients are solely an external open-protocol helper.

## 7. Encryption & Export Compliance
- `ITSAppUsesNonExemptEncryption = false`. Public-domain open-source software (`https://github.com/permissionlesstech/bitchat`), qualifying under EAR §742.15(b).

## 8. Privacy Manifests & Nutrition Labels
- All three targets bundle `PrivacyInfo.xcprivacy`; zero analytics/tracking SDKs (`NSPrivacyTracking = false`). Only opt-in push gateway DeviceID (APNs token) and UserID (Nostr pubkey) are declared under *App Functionality, Data Not Linked to You*.
