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

- **One-Time Prekey Envelopes (`sealPrekeyPayload` / `openPrekeyPayload`)**: Prologue `"bitchat-prekey-v1" || prekeyID_BE` (4-byte big-endian prekey ID). Seals to a recipient's gossiped ephemeral Curve25519 one-time prekey (`LocalPrekeyStore` / `PrekeyBundleStore`), providing **forward secrecy** once the recipient deletes the prekey: after mail sealed to it is opened, the private key is kept until senders can no longer seal to the last bundle that offered it (7 days after that bundle was generated, plus the 24-hour envelope lifetime), and at least 48 hours.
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

Handshake packets are unauthenticated until message 3 proves the sender's static key, so a packet that a waiting handshake cannot read is dropped and the handshake keeps waiting for the genuine message until its existing deadline (`NoiseHandshakeState.readMessage` leaves the transcript untouched when a read fails). The one exception is a responder that already owns a bounded retry, which fails over to that retry at once. An XX initiator already holds new keys once it has read message 2, and a responder that rolls back to its quarantined session turns the peer's next initiation away for the rollback cooldown. Every rollback therefore starts one convergence handshake itself. There are two exceptions, and both need that no earlier initiation was answered in the same rollback window. In the first, an attempt completed without proving the claimed static key: only its sender saw the answer. In the second, message 1 was rejected and got no answer. The restored keys are still shared then. A rejected message 1 also starts no rollback cooldown, so a peer that lost its session still gets an answer at once.

Nothing authenticated tells a device that starts such a handshake which keys its peer holds, and a peer that is in its own rollback cooldown answers no message 1. The handshake therefore does not delete the established session it is meant to replace. The session stays behind as receive-only state, like the quarantined session of a responder, and is deleted only when the new handshake has proved the peer's static key. If the handshake reaches its deadline without an answer, the session goes back into use and the handshake is tried again after one rollback cooldown (`NoiseSecurityConstants.ordinaryReconnectRollbackCooldown`), for as long as the peer stays reachable. The same holds for the handshake that follows an initiation deferred by the completion grace period.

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
- Offline courier envelopes sealed via `sealPrekeyPayload` inherit forward secrecy once the recipient deletes the consumed one-time prekey, up to about 8 days after the bundle that offered it was generated and at least 48 hours after first use (static-key fallback via `sealCourierPayload` does not provide forward secrecy)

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
- **DoS & rate limiting**: `NoiseRateLimiter` enforces handshake and message caps (`NoiseSecurityConstants`) alongside strict handshake (2 KiB) and message/private-file size ceilings. Handshake packets name their sender in an unauthenticated field, so handshakes are counted in separate budgets that such a packet cannot choose:
  - Handshakes this device starts: 10/min per target peer, 30/min in total. No inbound packet is charged here.
  - Handshakes an inbound packet starts or ends (answering as a responder, planning a handshake for an initiation that it defers, initiating because the packet could not be read, or ending a handshake in flight because the packet did not authenticate): 10/min per `NoiseHandshakeIngress`, which is the physical link the packet arrived on, counted separately for the peer that link is bound to and for every other sender the link carries. The radio names the link, no packet carries it, and a relay re-sends over its own connection, so a sender several hops away is only ever charged to the relayed budget of the links its packets come in on. There is no shared inbound total for one link to exhaust; the number of links the radio keeps bounds the sum.
  - The single retry the session manager owns after a timeout or rollback: 10/min per peer.
  - A packet for a handshake already in flight is unauthenticated until it completes that handshake and proves the peer's static key. One that does is not counted. One that does not is charged to its ingress when it ends the handshake or starts a retry, and can do neither once that budget is used up: the handshake is then put back exactly as the packet found it (`NoiseSession.handshakeCheckpoint()`) and keeps waiting, so the packet has no effect and the genuine message still completes the handshake.
  - Packets that are ignored are not counted: they create no state and no reply.
  - Messages: 100/sec per peer, 500/sec global.

## Protocol Versioning & Capability Negotiation

Binary wire packets carry an explicit 1-byte version header (`v1` / `v2` in `BinaryProtocol`), and authenticated capability flags (such as encrypted private media support) are exchanged inside established Noise sessions via `NoisePayloadType.authenticatedPeerState` (`0x21`) rather than unauthenticated plaintext handshakes. *(An earlier draft proposed separate `versionHello` / `versionAck` control packets; those were superseded by the versioned binary header and Noise-authenticated peer state.)*

## Future Enhancements

*(Note: Multi-device linking (`DeviceLinkingService`), encrypted identity backup/restore (`IdentityRecoveryKit`), and encrypted private groups (`GroupProtocol`) are already implemented in BitChat 2.x.)*

### Radio-Layer Privacy
- **Rotating on-air peer IDs**: Epoch-rotating mesh identifiers with static-key disclosure moved inside the encrypted handshake and shared-secret recognition tags for mutual favorites so passive scanners cannot link presence across sessions (`WHITEPAPER.md` §9)
- **Broader packet padding**: Extending length padding beyond `noiseEncrypted` and `noiseHandshake` frames

### Post-Quantum Readiness
- Hybrid post-quantum handshake patterns (e.g. X25519 + ML-KEM)
- Graceful algorithm negotiation via authenticated peer state

## Conclusion

BitChat's Noise implementation combines interactive `XX` sessions with domain-separated `X` courier/prekey envelopes to deliver authenticated, end-to-end encrypted communication over a lossy, decentralized Bluetooth LE mesh while remaining clear about its radio-layer metadata boundaries.
