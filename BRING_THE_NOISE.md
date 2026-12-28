# Bringing the Noise: Secure Communication in BitChat

## Overview

BitChat implements the Noise Protocol Framework for end-to-end encryption over its decentralized Bluetooth LE mesh network, providing mutual authentication, forward secrecy for interactive sessions (and prekey-sealed courier mail), replay protection, and authenticated capability exchange. This document details the Swift implementation in `bitchat/Noise/` and `bitchat/Services/NoiseEncryptionService.swift`.

## The Noise Protocol Framework

### Why Noise?

The Noise Protocol Framework offers:
- **Forward Secrecy**: Ephemeral Diffie-Hellman exchanges protect past interactive sessions (and consumed one-time prekey envelopes) even if static keys are later compromised
- **Handshake Identity Encryption**: Static keys are encrypted inside the Noise XX handshake transcript (see [Privacy](#privacy) for radio-layer caveats)
- **Simplicity**: Clean, auditable protocol with minimal complexity
- **Performance**: Efficient for resource-constrained mobile devices
- **Flexibility**: Supports interactive sessions (`XX`) and one-way store-and-forward envelopes (`X`)

### Handshake Patterns Used

#### Interactive Sessions: Noise XX
Connected peers establish live mesh sessions using `Noise_XX_25519_ChaChaPoly_SHA256`:
```
XX:
  -> e
  <- e, ee, s, es
  -> s, se
```

This three-message pattern provides:
- Mutual authentication of both peers' Curve25519 static keys
- Forward secrecy via fresh per-handshake ephemeral keys
- Resistance to key-compromise impersonation

#### Store-and-Forward Envelopes: Noise X with Domain Separation
Offline courier mail uses the one-way `Noise_X_25519_ChaChaPoly_SHA256` pattern (`-> e, es, s, ss`), which authenticates the sender's static key inside the ciphertext in a single message. Explicit Noise prologues enforce domain separation so one-way envelopes can never collide with interactive `XX` transcripts or with each other:

- **One-Time Prekey Envelopes (`sealPrekeyPayload` / `openPrekeyPayload`)**: Prologue `"bitchat-prekey-v1" || prekeyID_BE` (4-byte big-endian prekey ID). Seals to a recipient's gossiped ephemeral Curve25519 one-time prekey (`LocalPrekeyStore` / `PrekeyBundleStore`), providing **forward secrecy** once the recipient consumes and retires the prekey after a 48-hour spray-and-wait redelivery grace window.
- **Static-Key Courier Fallback (`sealCourierPayload` / `openCourierPayload`)**: Prologue `"bitchat-courier-v1"`. Used only when no prekey bundle is cached for the recipient; provides sender authentication and confidentiality, but **no forward secrecy** against later compromise of the recipient's static key.

## Implementation Architecture

### Core Components

#### `NoiseEncryptionService` (`bitchat/Services/NoiseEncryptionService.swift`)
High-level service coordinating identity keys, sessions, prekeys, courier sealing, and rate limiting:
```swift
final class NoiseEncryptionService {
    private let staticIdentityKey: Curve25519.KeyAgreement.PrivateKey
    let staticIdentityPublicKey: Curve25519.KeyAgreement.PublicKey
    private let signingKey: Curve25519.Signing.PrivateKey
    let signingPublicKey: Curve25519.Signing.PublicKey
    private let sessionManager: NoiseSessionManager
    private var peerFingerprints: [PeerID: String] = [:]
    private let rateLimiter = NoiseRateLimiter()
    private let localPrekeys: LocalPrekeyStore
}
```

#### `NoiseSession` (`bitchat/Noise/NoiseSession.swift`)
Individual session state for a single peer, protected by `OSAllocatedUnfairLock`:
```swift
class NoiseSession: @unchecked Sendable {
    let peerID: PeerID
    let role: NoiseRole
    private var state: NoiseSessionState = .uninitialized
    private var handshakeState: NoiseHandshakeState?
    private var sendCipher: NoiseCipherState?
    private var receiveCipher: NoiseCipherState?
    private let localStaticKey: Curve25519.KeyAgreement.PrivateKey
    private var remoteStaticPublicKey: Curve25519.KeyAgreement.PublicKey?
    private let sessionLock = OSAllocatedUnfairLock()
}
```

#### `NoiseSessionManager` (`bitchat/Noise/NoiseSessionManager.swift`)
Thread-safe session lifecycle manager consolidating all per-peer state into a single `PeerID`-keyed `PeerSessionSlot` (active session, opaque generation UUID, initiator/responder handshake timeouts, receive-only `QuarantinedTransport` rollback state during unauthenticated reconnects, and bounded handshake recovery):
```swift
final class NoiseSessionManager {
    private struct PeerSessionSlot {
        var session: NoiseSession?
        var generation: UUID?
        var quarantinedTransport: QuarantinedTransport?
        // ... handshake timeout and bounded recovery state
    }

    private var slots: [PeerID: PeerSessionSlot] = [:]
    private let managerQueue = DispatchQueue(label: "chat.bitchat.noise.manager")
    private let callbackQueue = DispatchQueue(label: "chat.bitchat.noise.callbacks")
}
```

### Handshake Flow (Noise XX)

1. **Initiator sends ephemeral key (`-> e`)**:
   `NoiseHandshakeState.writeMessage()` generates a fresh Curve25519 ephemeral key pair and emits the 32-byte public key (`NoiseSecurityConstants.xxInitialMessageSize`).
2. **Responder replies (`<- e, ee, s, es`)**:
   Generates its ephemeral key, mixes `ee`, encrypts and authenticates its static public key under the derived symmetric state, and mixes `es`.
3. **Initiator finishes (`-> s, se`)**:
   Encrypts and authenticates its static public key, mixes `se`, and splits the symmetric state via HKDF-SHA256 into independent send/receive `NoiseCipherState` instances (`useExtractedNonce: true`).

### Session Management

Sessions are keyed by `PeerID` and managed with generation tracking, collision handling, rollback quarantine, and periodic rekey checks (`rekeyCheckInterval = 60s`):

```swift
// Session lookup by PeerID
func getSession(for peerID: PeerID) -> NoiseSession?

// Session removal on disconnect / teardown
func removeSession(for peerID: PeerID)

// Rekey detection (24h age or 1,000,000,000 messages)
func getSessionsNeedingRekey() -> [(peerID: PeerID, needsRekey: Bool)]
```

## Hybrid Post-Quantum Session Upgrade (Opt-In)

Noise `XX` keys come from X25519 alone, so an attacker who records a session today could decrypt it once a large quantum computer exists ("harvest now, decrypt later"). BitChat 2.x can upgrade an established `XX` session with one hybrid key encapsulation, **X-Wing** (ML-KEM-768 combined with X25519, `draft-connolly-cfrg-xwing-kem`), and mix its secret into fresh transport keys. The upgraded keys stay secret unless *both* X25519 and ML-KEM-768 are broken.

- **Opt-in and capability-gated**: *Settings → Privacy & Mode → Post-Quantum Private Chats* (`PostQuantumSettings`). It is offered only on iOS / macOS 26 or later, where CryptoKit ships `XWingMLKEM768X25519`. It applies to Bluetooth mesh private chats; Nostr-routed DMs and courier/prekey envelopes are unchanged.
- **Authenticated negotiation only**: a device that opts in sets `PeerCapabilities.hybridPQRekey` (bit 15) inside its Noise-authenticated peer state (`0x21`). The bit is never put in the public announce, so it cannot be read from announces or stripped by a radio-layer attacker. Toggling the setting re-sends `0x21` to live sessions, so peers learn promptly that the offer was made or withdrawn. A panic wipe turns the setting off.
- **The exchange itself is visible**: the init pads to a 1,536-byte frame and the response to 1,280 bytes, while ordinary private messages mostly fit 256 or 512 bytes. Both are fragmented, and fragment headers show the fragment count and the original packet type in clear. A listener who sees that pair right after a handshake can guess that both devices opted in.
- **Interoperable**: the upgrade never changes the `XX` handshake. Android reads a handshake payload into a 352-byte buffer, so a 1.2 KB X-Wing key inside the handshake would break the handshake with those clients; running the exchange after the handshake avoids that. Peers that do not offer the bit (older iOS builds, Android) see ordinary sessions. The `Split()` change below leaves the two standard transport keys byte-for-byte identical.
- **Scope**: this protects confidentiality against future quantum decryption. Peer authentication is still the classical `XX` static-key authentication. Traffic sent before the upgrade switches keys (the messages flushed at handshake completion, then roughly two more round trips) is protected only by the classical keys. That includes copies kept for redelivery: an unacknowledged DM is resent when the next session starts, before that session upgrades, so a DM that first went out on upgraded keys can also travel under classical keys (as can its courier and Nostr fallbacks, which this upgrade does not cover). Each session upgrades at most once; the next `XX` handshake starts a fresh session that upgrades again.

### Wire Exchange

The Noise *initiator* of the session starts, after it receives the responder's authenticated peer state with bit 15, so the two sides never race. All messages are ordinary `noiseEncrypted` packets with the typed payloads below. The transport consumes them; they never reach the UI, Nostr, or offline queues.

| Step | Payload type | Direction | Encrypted under | Body |
|------|--------------|-----------|-----------------|------|
| 1 | `hybridRekeyInit` (`0x26`) | initiator → responder | current keys | `[0x01][suite][attempt: u32 BE][rekeyID: 16][X-Wing public key: 1,216]` |
| 2 | `hybridRekeyResponse` (`0x27`) | responder → initiator | current keys | `[0x01][suite][rekeyID: 16][X-Wing ciphertext: 1,120]` |
| 3 | `hybridRekeyConfirm` (`0x28`) | initiator → responder | **new** initiator→responder key | `[0x01][phase=keysReady 0x00][rekeyID: 16]` |
| 4 | `hybridRekeyConfirm` (`0x28`) | responder → initiator | **new** responder→initiator key | `[0x01][phase=switched 0x01][rekeyID: 16]` |
| 5 | `hybridRekeyConfirm` (`0x28`) | initiator → responder | **new** initiator→responder key | `[0x01][phase=switched 0x01][rekeyID: 16]` |

`keysReady` means "I hold the new keys but may still send ordinary traffic on the old ones". `switched` means "I now send only on the new keys". The responder answers `keysReady` and the initiator answers `switched`, so the exchange cannot loop.

Suite `0x01` is X-Wing. Each init uses a fresh ephemeral X-Wing key pair and a random `rekeyID`. `attempt` increases with every init in a session, and the responder answers each value only once and in order, so a retried init that overtakes or trails the original can never replace keys the initiator is already using.

### Key Schedule

The final `XX` `Split()` computes a third HKDF output, `rekeyRoot`. Noise's HKDF computes its outputs in sequence, so outputs 1 and 2 are unchanged. Both sides then compute:

```
transcript = SHA-256("bitchat-noise-hybrid-rekey-v1" || suite || attempt(u32 BE) || rekeyID
                     || len(pk)(u32 BE) || pk || len(ct)(u32 BE) || ct || handshakeHash)
okm = HKDF-SHA256(ikm  = rekeyRoot || xwingSharedSecret,
                  salt = transcript,
                  info = "bitchat-noise-hybrid-rekey-v1 keys",
                  L    = 64)
initiatorToResponder = okm[0..<32]
responderToInitiator = okm[32..<64]
```

`rekeyRoot` depends on every `XX` Diffie-Hellman and the X-Wing secret is fresh, so the new keys need both the classical session and the KEM. `handshakeHash` binds the transcript to the exact handshake (the chaining key alone does not cover the prologue or payloads). `rekeyRoot` is wiped as soon as the new keys are promoted.

[`docs/hybrid-rekey-test-vectors.json`](docs/hybrid-rekey-test-vectors.json) pins the `rekeyRoot` of the official Noise `XX` vector, this key schedule, and a complete session exchange (handshake hash, packets, and every new-key ciphertext). An independent stdlib-only Python implementation generated it after reproducing the official vector, and `HybridRekeyVectorTests` replays it through `NoiseSession`.

### Switching Keys Without Losing Messages

BLE mesh delivery is lossy and can reorder packets, so neither side switches until it has proof that the other holds the new keys:

1. After step 2, the responder holds the new keys as *pending* and keeps sending on the current keys.
2. When the initiator processes step 2, it also holds the new keys as pending. Only confirmations use the new send key; ordinary traffic stays on the current keys. If the key agreement ever diverged, the confirmation fails to authenticate, neither side switches, and nothing is lost.
3. The first ciphertext that authenticates under a pending receive key *promotes* the pending pair: both directions switch. The responder promotes on step 3, then sends step 4 under its new key, which promotes the initiator.
4. The replaced receive key is *retired*, not deleted, so packets sealed earlier still open. It stays valid with no deadline until the peer proves it sends only on the new keys (ordinary traffic, or a `switched` confirmation). Then it stays valid for `NoiseSecurityConstants.hybridRekeyRetiredReceiveGrace` (10 minutes), and every successful old-key decryption extends that window. A private file is a single ciphertext that opens only after its last fragment arrives, and large or queued transfers can take minutes. Expired keys are wiped on the next decryption.
5. A session reports `hybrid` only when both directions use the new keys *and* the peer has proven that it switched.

Failed trial decryptions do not change cipher state, so trying the current, pending, and retired keys in turn is safe. Every limit below only bounds effort; none of them can lose a message.

- Each session gets one attempt. The initiator sends its init at most `TransportConfig.hybridRekeyMaxInitAttempts` (3) times. Every init carries a fresh key pair, so only an answer to the newest init counts. The wait therefore doubles (8 s, 16 s, then 32 s for the last), so answers up to 32 s late still complete. If none arrives, the attempt is abandoned and the session stays classical until its next `XX` handshake.
- The initiator sends its `keysReady` confirmation up to 4 times, 4 s apart; an answer to any copy completes the switch. If every copy is lost, both sides keep using the classical keys. If only the answers are lost, the responder's next ordinary message on its new keys still promotes the initiator.
- Retries are neither paused nor queued. A replaced or quarantined session ends them, and the session stays classical.
- Turning the setting on starts an upgrade in live sessions that have not tried yet. Turning it off stops attempts that have not exchanged keys yet. A session that already tried, or already switched, keeps its result until its next handshake.

## Integration with BitChat

### Peer Identity & Static Peer IDs

BitChat does **not** currently implement on-air peer ID rotation. On the BLE mesh, a device's 8-byte `PeerID` is derived deterministically from the first 8 bytes of the SHA-256 fingerprint of its persistent Curve25519 static public key (`PeerID(publicKey:)`). This identifier remains stable across sessions and reboots and only changes when the local identity is replaced via panic wipe. Rotating on-air peer IDs is planned future work (see `WHITEPAPER.md` §3, §8, §9 and `docs/privacy-assessment.md`).

### Message Encryption

Private mesh payloads are encrypted through established `NoiseSession` instances (or sealed with Noise `X` for offline courier delivery):

```swift
// Encrypt message for a peer with an established Noise XX session
let encrypted = try noiseService.encrypt(messageData, for: peerID)

// Decrypt message from a peer
let decrypted = try noiseService.decrypt(encryptedData, from: peerID)
```

## Security Properties

### Forward Secrecy
- Ephemeral Curve25519 keys are generated for each Noise `XX` handshake
- Past interactive sessions cannot be decrypted if static keys are later compromised
- Automatic rekey after 24 hours (`NoiseSecurityConstants.sessionTimeout`) or 1,000,000,000 messages (`NoiseSecurityConstants.maxMessagesPerSession`)
- Offline courier envelopes sealed via `sealPrekeyPayload` inherit forward secrecy once the recipient consumes and deletes the one-time prekey after its 48-hour redelivery grace window (static-key fallback via `sealCourierPayload` does not provide forward secrecy)

### Authentication & Replay Protection
- Mutual authentication of Curve25519 static keys during the `XX` handshake (and sender static key authentication inside `X` envelopes)
- ChaCha20-Poly1305 AEAD tags authenticate every message and reject tampering
- Constant-time Curve25519 public-key validation rejects all-zero keys and RFC 7748 low-order points (`NoiseHandshakeState.validatePublicKey`)
- Sliding-window replay protection (`NoiseCipherState`) uses a 4-byte extracted big-endian transport nonce and an O(1) 32-word circular bitmap tracking a 1024-message window, rejecting replayed or out-of-window nonces while tolerating out-of-order BLE mesh delivery

### Privacy
- **Handshake-level identity encryption**: Inside the Noise `XX` handshake transcript itself, both static public keys are encrypted before transmission.
- **Radio-layer caveats**: BLE announcements carry the nickname, persistent Noise static public key, and Ed25519 signing public key in cleartext, and every packet header carries the persistent static-key-derived 8-byte `PeerID`. Passive listeners in radio range can therefore correlate a device across sessions and locations (see `WHITEPAPER.md` §3, §8 and `docs/privacy-assessment.md`).
- **Scoped padding**: PKCS#7-style length padding (`MessagePadding`, 256-byte buckets up to 2,048 bytes) is applied to `noiseEncrypted` and `noiseHandshake` frames only; other packet types (public messages, announcements, board posts, group messages, fragments, files, and voice frames) travel at their natural length.

## Implementation Details

### Cryptographic Primitives
- **DH**: X25519 (Curve25519)
- **Cipher**: ChaCha20-Poly1305 (AEAD)
- **Hash**: SHA-256
- **KDF**: HKDF-SHA256
- **Hybrid KEM (opt-in session upgrade)**: X-Wing (ML-KEM-768 + X25519) via CryptoKit `XWingMLKEM768X25519`

### Error Handling

Core protocol errors defined in `bitchat/Noise/NoiseProtocol.swift`:
```swift
enum NoiseError: Error {
    case uninitializedCipher
    case invalidCiphertext
    case handshakeComplete
    case handshakeNotComplete
    case missingLocalStaticKey
    case missingKeys
    case invalidMessage
    case authenticationFailure
    case invalidPublicKey
    case replayDetected
    case nonceExceeded
}
```
Higher-level session lifecycle and policy checks additionally surface `NoiseSessionError` (`invalidState`, `notEstablished`, `sessionNotFound`, `alreadyEstablished`, `peerIdentityMismatch`), `NoiseSecurityError` (`sessionExpired`, `sessionExhausted`, `messageTooLarge`, `invalidPeerID`, `rateLimitExceeded`), and `NoiseEncryptionError`.

## Performance & Resilience

- **Low-contention locking**: `NoiseSession` uses `OSAllocatedUnfairLock`, and `NoiseSessionManager` serializes per-peer slot state on a dedicated serial `DispatchQueue(label: "chat.bitchat.noise.manager")` while dispatching lifecycle callbacks on a separate serial `callbackQueue` (`"chat.bitchat.noise.callbacks"`).
- **Lazy handshake initiation & collision recovery**: Sessions are created on demand, simultaneous handshakes resolve deterministically without losing an already-established session (via receive-only `QuarantinedTransport` rollback), and bounded recovery retries prevent handshake storms.
- **DoS & rate limiting**: `NoiseRateLimiter` enforces per-peer and global handshake/message caps (`NoiseSecurityConstants`: 10 handshakes/min per peer, 30/min global; 100 messages/sec per peer, 500/sec global) alongside strict handshake (2 KiB) and message/private-file size ceilings.

## Protocol Versioning & Capability Negotiation

Binary wire packets carry an explicit 1-byte version header (`v1` / `v2` in `BinaryProtocol`), and authenticated capability flags (such as encrypted private media support) are exchanged inside established Noise sessions via `NoisePayloadType.authenticatedPeerState` (`0x21`) rather than unauthenticated plaintext handshakes. *(An earlier draft proposed separate `versionHello` / `versionAck` control packets; those were superseded by the versioned binary header and Noise-authenticated peer state.)*

## Future Enhancements

*(Note: Multi-device linking (`DeviceLinkingService`), encrypted identity backup/restore (`IdentityRecoveryKit`), and encrypted private groups (`GroupProtocol`) are already implemented in BitChat 2.x.)*

### Radio-Layer Privacy
- **Rotating on-air peer IDs**: Epoch-rotating mesh identifiers with static-key disclosure moved inside the encrypted handshake and shared-secret recognition tags for mutual favorites so passive scanners cannot link presence across sessions (`WHITEPAPER.md` §9)
- **Broader packet padding**: Extending length padding beyond `noiseEncrypted` and `noiseHandshake` frames

### Post-Quantum Readiness
*(The opt-in hybrid X-Wing session upgrade with negotiation via authenticated peer state is implemented; see "Hybrid Post-Quantum Session Upgrade" above.)*
- Post-quantum peer authentication (today the upgrade protects confidentiality only)
- Post-quantum protection for offline courier / prekey envelopes (Noise `X`)
- A strict mode that holds outbound private messages until the upgrade completes
- Android support for the upgrade, so cross-platform sessions benefit too

## Conclusion

BitChat's Noise implementation combines interactive `XX` sessions with domain-separated `X` courier/prekey envelopes to deliver authenticated, end-to-end encrypted communication over a lossy, decentralized Bluetooth LE mesh while remaining clear about its radio-layer metadata boundaries.
