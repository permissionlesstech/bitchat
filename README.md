<img width="256" height="256" alt="icon_128x128@2x" src="https://github.com/user-attachments/assets/90133f83-b4f6-41c6-aab9-25d0859d2a47" />

## bitchat

A decentralized peer-to-peer messaging app with dual transport architecture: local Bluetooth mesh networks for offline communication and internet-based Nostr protocol for global reach. No accounts, no phone numbers, no central servers. It's the side-groupchat.

[bitchat.free](https://bitchat.free)

📲 [App Store](https://apps.apple.com/us/app/bitchat-mesh/id6748219622)

📲 [Play Store](https://play.google.com/store/apps/details?id=com.bitchat.droid)

### Getting a copy you can trust

Install from the App Store, or build from source you have verified. A compiled build from anywhere else cannot be verified — see [Verifying bitchat](docs/VERIFYING-A-BUILD.md) for how to check source against the per-release hash manifest, and for what to do if that is the only build you can get.

This matters more than it usually would: this repository has been the target of takedown demands, and when a repository or releases page disappears, mirrors appear that nobody can check.

## License

This project is released into the public domain. See the [LICENSE](LICENSE) file for details.

## Features

- **Dual Transport Architecture**: Bluetooth mesh for offline + Nostr protocol for internet-based messaging
- **Tor Routing (On by Default)**: Optional internet traffic (Nostr relays, Blossom media, Cashu mints, and push gateway registration) routes over an embedded Arti Tor runtime by default in both Everyday Mode and Stealth Mode
- **Location-Based Channels**: Geographic chat rooms using geohash coordinates over global Nostr relays
- **Intelligent Message Routing**: Automatically chooses best transport (Bluetooth → Nostr fallback → store-and-forward couriers)
- **Decentralized Mesh Network**: Automatic peer discovery and multi-hop message relay over Bluetooth LE
- **Privacy First**: No accounts, no phone numbers, no messaging servers. Note that the mesh does use a persistent per-device identifier derived from your identity key — see [the whitepaper](WHITEPAPER.md) on identity and metadata for what a nearby radio can observe
- **Private Message End-to-End Encryption**: [Noise Protocol](https://noiseprotocol.org) for mesh (with one-time prekeys for forward-secret courier mail), and NIP-17 / NIP-44 v2 / NIP-59 (plus legacy `v2:` fallback) over Nostr
- **Private Groups**: End-to-end encrypted group chats (`GroupProtocol`) with ChaCha20-Poly1305 encryption, Ed25519-signed membership/epoch updates, and dual mesh + Nostr delivery
- **Offline Crew Mode**: Opt-in per-group encrypted GPS pins (Crew Radar), check-ins (Safe, Moving, Meetup, SOS), and copy/paste Crew invite links, stored in RAM only with automatic TTL expiry and hard-disabled in Stealth Mode
- **Blossom End-to-End Encrypted Media**: Photos and voice notes in remote 1:1 DMs (and voice notes in private groups; group photo attachments are not yet enabled in the composer) are encrypted locally with per-file AES-256-GCM keys before uploading ciphertext to Blossom servers over Tor
- **Tri-Band Radio Fabric**: Optional radio layers around the BLE mesh — Ultra Wideband (`NearbyInteraction`) indoor Crew Radar and speed-of-light Point-to-Verify, ephemeral AEAD direct P2P Wi-Fi (AWDL / Bonjour) local media bursts with automatic BLE fallback, and a BLE-attached LoRa bridge (Meshtastic / RNode KISS) — all hard-disabled in Stealth Mode (see [Tri-Band Radio Fabric](docs/TRI-BAND-RADIO.md))
- **Push-to-Talk / Walkie-Talkie**: Live hold-to-talk audio over Bluetooth mesh
- **Lock-Screen Push-to-Talk**: System-integrated hold-to-talk on iOS via Apple's `PushToTalk` framework (`PTChannelManager` / `SystemPTTChannelManager`) with Dynamic Island and headset controls (automatically unpinned and redacted in Stealth Mode)
- **Cashu Ecash Wallet**: Optional Chaumian ecash wallet (NUT-01/02/03/07/09/12) routed over Tor
- **Backup & Device Linking**: Passphrase-encrypted portable identity backups (`IdentityRecoveryKit`) and short-lived copy/paste encrypted device-linking codes protected by a 24-character pairing code (`DeviceLinkingService`)
- **Opt-In Background Push Notifications**: Zero-knowledge APNs wake-ups (Everyday Mode only, off by default) decrypted locally on-device by the Notification Service Extension
- **IRC-Style Commands**: Familiar `/slap`, `/msg`, `/who` style interface
- **Universal App**: Native support for iOS and macOS (including adaptive two-column master-detail split layout and keyboard shortcuts on wide macOS windows)
- **Emergency Panic Wipe**: Available in Settings; in Stealth Mode (and 1.x upgrades until changed), triple-tapping the top header bar opens a confirmation alert before wiping all local keys, history, media, wallet data, and active state
- **Performance Optimizations**: LZ4 message compression, adaptive battery modes, and optimized networking

## [Technical Architecture](https://deepwiki.com/permissionlesstech/bitchat)

BitChat uses a **hybrid messaging architecture** with two complementary transport layers:

### Bluetooth Mesh Network (Offline)

- **Local Communication**: Direct peer-to-peer within Bluetooth range
- **Multi-hop Relay**: Messages route through nearby devices (max 7 hops)
- **No Internet Required**: Works completely offline in disaster scenarios
- **Noise Protocol Encryption**: End-to-end encryption with forward secrecy for live sessions, and one-time prekey bundles for forward-secret store-and-forward courier mail (falling back to static Noise X when no prekey bundle is cached — see the whitepaper)
- **Binary Protocol**: Compact packet format optimized for Bluetooth LE constraints
- **Automatic Discovery**: Peer discovery and connection management
- **Adaptive Power**: Battery-optimized duty cycling

### Nostr Protocol (Internet)

- **Global Reach**: Connect with users worldwide via internet relays
- **Location Channels**: Geographic chat rooms using geohash coordinates
- **340+ Relay Network**: Distributed across the globe for reliability (`relays/online_relays_gps.csv`)
- **Encrypted Private Envelopes**: Standard NIP-17 / NIP-44 v2 / NIP-59 gift-wrapped private messages over Nostr relays, with backward-compatible support for BitChat's legacy `v2:` XChaCha20-Poly1305 envelopes
- **Ephemeral Keys**: Fresh cryptographic identity per geohash area

BitChat supports **both** standard **NIP-17 / NIP-44 v2 / NIP-59** encrypted
envelopes (for interoperability with standard Nostr clients and linked-device
self-copies) and BitChat's legacy `v2:`-prefixed XChaCha20-Poly1305 format
inside kind-1059 events for backward compatibility with older BitChat clients.

### Channel Types

#### `mesh #bluetooth`

- **Transport**: Bluetooth Low Energy mesh network
- **Scope**: Local devices within multi-hop range
- **Internet**: Not required
- **Use Case**: Offline communication, protests, disasters, remote areas

#### Location Channels (`building #dr5rsj7g`, `block #dr5rsj7`, `neighborhood #dr5rsj`, `region #dr`)

- **Transport**: Nostr protocol over internet
- **Scope**: Geographic areas defined by geohash precision
  - `building` (8 chars): Building/venue level
  - `block` (7 chars): City block level
  - `neighborhood` (6 chars): District/neighborhood
  - `city` (5 chars): City level
  - `province` (4 chars): State/province
  - `region` (2 chars): Country/large region
- **Internet**: Required (connects to Nostr relays)
- **Use Case**: Location-based community chat, local events, regional discussions

### Direct Message Routing

Private messages use **intelligent transport selection**:

1. **Bluetooth First** (preferred when available)

   - Direct connection with established Noise session
   - Fastest and most private option

2. **Nostr Fallback** (when Bluetooth unavailable)

   - Uses recipient's Nostr public key
   - Standard NIP-17 / NIP-44 v2 / NIP-59 gift-wrapped encrypted envelopes (with backward-compatible legacy `v2:` XChaCha20-Poly1305 interoperability)
   - Routes through global relay network (over Tor by default)

3. **Smart Queuing** (when neither available)
   - Messages queued until transport becomes available
   - Automatic delivery when connection established

For detailed protocol documentation, see the [Technical Whitepaper](WHITEPAPER.md).

## Setup

### Option 1: Using Xcode

```bash
open bitchat.xcodeproj
```

For a signed device build, create your ignored local configuration and replace
the example team ID with your Apple Developer Team ID:

```bash
cp Configs/Local.xcconfig.example Configs/Local.xcconfig
```

`Local.xcconfig.example` configures `DEVELOPMENT_TEAM`, `PRODUCT_BUNDLE_IDENTIFIER`, `APP_GROUP_ID`, `PUSH_KEYCHAIN_GROUP`, and `SHARE_KEYCHAIN_GROUP` from that team ID, and switches the Notification Service Extension to the non-filtering entitlements file (`NSE_CODE_SIGN_ENTITLEMENTS` / `NSE_NOTIFICATION_FILTERING_ENTITLED = NO`) since `com.apple.developer.usernotifications.filtering` is an Apple-managed capability scoped to `chat.bitchat.NotificationServiceExtension`. The entitlement files already reference these build settings (`$(APP_GROUP_ID)`, `$(PUSH_KEYCHAIN_GROUP)`, and `$(SHARE_KEYCHAIN_GROUP)`), so tracked project or entitlement files do not need to be edited.

Useful command-line checks from the repository root:

```bash
# macOS Debug build without signing
xcodebuild -project bitchat.xcodeproj -scheme "bitchat (macOS)" \
  -configuration Debug CODE_SIGNING_ALLOWED=NO build

# Full SwiftPM test suite
swift test

# iOS simulator tests
xcodebuild -project bitchat.xcodeproj -scheme "bitchat (iOS)" \
  -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 17' test
```

If `iPhone 17` is unavailable, choose an installed simulator from:

```bash
xcodebuild -showdestinations -project bitchat.xcodeproj -scheme "bitchat (iOS)"
```

For physical Bluetooth delivery, backgrounding and relay checks, follow the
[three-iPhone procedure](docs/DEVICE-DELIVERY-CHECK.md).

### Option 2: Using `just`

```bash
brew install just
just check
just run
```

`just build` and `just run` use the current `bitchat (macOS)` scheme and keep
Xcode output in the ignored `.DerivedData/` directory. They never patch source,
project, configuration, or entitlement files.

`just clean` removes only `.DerivedData/` and `.build/`. It does not invoke Git
or restore tracked files, so uncommitted work is preserved. `just test` runs the
SwiftPM suite and `just test-ios` runs the iPhone 17 simulator suite.

## Localization

- App localizations live in `bitchat/Localizable.xcstrings` (61 locales). Xcode generates `Localizations.zlib` in the built app's resources. SwiftPM compiles the main catalog directly. The tracked plural catalog is `bitchat/Resources/LocalizablePlurals.xcstrings` and system permission prompts live in `bitchat/Resources/InfoPlist.xcstrings`.
- Share extension strings live in `bitchatShareExtension/Localization/Localizable.xcstrings` (61 locales), and Notification Service Extension strings live in `bitchatNotificationServiceExtension/Localization/Localizable.xcstrings` (61 locales).
- Prefer keys that describe intent (`app_info.settings.hide_previews.title`) and reuse existing ones where possible. After editing `bitchat/Localizable.xcstrings`, regenerate the plural catalog with `python3 scripts/compress_localizations.py --input bitchat/Localizable.xcstrings --plurals-out bitchat/Resources/LocalizablePlurals.xcstrings` and verify 61-locale parity with `swift test --filter LocalizationCoverageTests`.
- Run `xcodebuild -project bitchat.xcodeproj -scheme "bitchat (macOS)" -configuration Debug CODE_SIGNING_ALLOWED=NO build` to compile-check any localization updates.

### Adding or changing a string

- Put the key in the catalog of the target that shows the text: the app, the share extension, or the Notification Service Extension. Each target bundles only its own catalog.
- Give the key a value in every locale of that catalog. The coverage tests fail on a missing or empty value, so no user falls back to English.
- Keep every placeholder from the English value (`%@`, `%lld`, `%1$@`), and keep links and `#hashtag` tokens separated from the words around them.
- A value in a non-Latin-script locale must not be a copy of the English text. Keys that are the same in every language, such as the app name, are listed in `allowedVerbatimKeys` in `bitchatTests/LocalizationCoverageTests.swift`.
- For a plural key, give each locale the plural categories its language uses, then regenerate `LocalizablePlurals.xcstrings` with the command above.

### Adding a locale

- Add the locale to every key in the three `Localizable.xcstrings` catalogs and in `bitchat/Resources/InfoPlist.xcstrings`, then regenerate `LocalizablePlurals.xcstrings`.
- Add the code to `knownRegions` in `bitchat.xcodeproj/project.pbxproj`.
- Update the locale counts in this section.
- The in-app language picker lists the locales of the built bundle, so it needs no change.

### Review state and corrections

- Nothing in this repository reads a value's `state`: not the runtime loader, not `scripts/compress_localizations.py`, not the tests. `needs_review` marks a value for a person to check; it does not fail a test.
- Corrections from speakers of a language are welcome. A correction can change one locale and leave the others as they are.
